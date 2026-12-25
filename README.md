# actions

Shared GitHub Actions for ZeroAE repos.

## upload-artifact and download-artifact

These two actions save and fetch a workflow run's files in the **artifact
store** of the ZeroAE CI runners
([zeroae/ci-runner](https://github.com/zeroae/ci-runner)), not in GitHub's
artifact storage. Use them when GitHub refuses artifact uploads ("Artifact
storage quota has been hit"). Each takes the `actions/upload-artifact` and
`actions/download-artifact` inputs that the store supports. A job already on
the CI runners switches by changing each `uses:` line and adding
`id-token: write` to its `permissions:`.

### Before

```yaml
jobs:
  build:
    runs-on: [self-hosted, ci-spot, ci-cpu-4, x64, "ci-job-${{ github.run_id }}-${{ github.run_attempt }}-build-${{ strategy.job-index }}"]
    steps:
      - run: make dist
      - uses: actions/upload-artifact@v4
        with:
          name: dist
          path: dist
  test:
    needs: build
    runs-on: [self-hosted, ci-spot, ci-cpu-4, x64, "ci-job-${{ github.run_id }}-${{ github.run_attempt }}-test-${{ strategy.job-index }}"]
    steps:
      - uses: actions/download-artifact@v4
        with:
          name: dist
          path: dist
```

### After

```yaml
jobs:
  build:
    runs-on: [self-hosted, ci-spot, ci-cpu-4, x64, "ci-job-${{ github.run_id }}-${{ github.run_attempt }}-build-${{ strategy.job-index }}"]
    permissions:
      id-token: write   # the actions trade a GitHub OIDC token for AWS access
      contents: read
    steps:
      - run: make dist
      - uses: zeroae/actions/upload-artifact@v1
        with:
          name: dist
          path: dist
  test:
    needs: build
    runs-on: [self-hosted, ci-spot, ci-cpu-4, x64, "ci-job-${{ github.run_id }}-${{ github.run_attempt }}-test-${{ strategy.job-index }}"]
    permissions:
      id-token: write
      contents: read
    steps:
      - uses: zeroae/actions/download-artifact@v1
        with:
          name: dist
          path: dist
```

The `runs-on` labels follow the CI runners' label contract, job label
included: see [zeroae/ci-runner](https://github.com/zeroae/ci-runner#readme).
Setting `permissions:` on a job replaces the workflow's defaults, so list
every permission the job needs, `contents: read` included.

### Inputs and outputs

| Action | Input | |
|---|---|---|
| upload | `name` | Required. 1 to 128 characters of `[A-Za-z0-9._-]`, not starting with `.`. |
| upload | `path` | Required. One file or one directory. |
| download | `name` | Required. |
| download | `path` | Where to put it. Defaults to the workspace. A single file is written to `<path>/<name>`. |
| both | `role-arn`, `function-name`, `region` | The stack's `ArtifactRoleArn`, `ArtifactBrokerFunctionName` and region. They default to the live `ci-runner` stack. Override them only to test a stack deployed from a branch. |

Upload outputs `key` (`<repository id>/<run id>/<attempt>/<name>`) and
`size` (the bytes stored). Download outputs `path` (absolute) and `attempt`
(the run attempt that saved the artifact).

**A directory** is zipped with the paths relative to it, and download
unpacks it the same way into `path`: `dist/a/b.txt` comes back as
`<path>/a/b.txt`.

A directory can't hold a file named `.zeroae-artifact-directory` at its root:
the actions use that name to mark a directory upload.

**A single file** is stored as is, and download writes it to `<path>/<name>`
without an unzip step. Because the store keeps only the name, a single file's
artifact `name` must be its base name: `path: out/app` needs `name: app`.
Upload refuses a different name, so the file is never renamed on the way
back. Upload the directory if you want the artifact under another name.

**Re-runs:** a download takes the newest copy saved at or before its own run
attempt. After "Re-run failed jobs", a re-run job therefore gets the
artifacts that passed jobs saved in the first attempt. The downloading job
must `needs:` the uploading one.

### How it differs from GitHub's actions

- **CI runners only.** The store's bucket accepts transfers only from inside
  the runners' VPC. On a GitHub-hosted runner the transfer fails with "works
  only from the CI runners".
- **Private org repos only.** The store refuses public repos (`public_repo`)
  and other orgs (`wrong_org`).
- **Same run only.** An artifact can't be fetched from another workflow run,
  with `gh run download`, or from the GitHub UI, which doesn't list it.
- **7-day expiry**, with no `retention-days` input.
- **One path per artifact**, with no globs or lists, and no
  `if-no-files-found` input: a `path` that matches nothing, or an empty
  directory, always fails.
- **At most 5 GiB** after zipping. A larger file is refused before anything
  is sent.
- **No overwrite.** Each name can be saved once per run attempt, so matrix
  jobs need a name each (`exists`, or a 412 when two jobs race).

### Errors

Each failure ends the step with an `::error` line naming its cause:

- The store's refusals carry the broker's code and message: `bad_name`,
  `too_large`, `exists`, `not_found`, `bad_token`, `wrong_org`,
  `public_repo`.
- "Add 'permissions: id-token: write'" means the job can't request an OIDC
  token.
- "the OIDC token request for audience … failed" means GitHub's token service
  gave no token. The actions ask again after an answer such as 503, a timeout
  or a refused connection, for at most 100 seconds.
- "works only from the CI runners" means S3 refused the transfer with a 403
  from outside the VPC.

### Security

The actions use the AWS CLI, `curl`, `jq` and `zip`/`unzip`, all on the
runner image, and no third-party action. The artifact role's credentials are
held only by the action's own step and are never exported to the job, so
later steps can't use the role.

### Versions

Use `@v1`. Each release pushes a `v1.x.y` tag, which never moves, and the
release workflow then moves `v1` to it if it is the highest `v1.x.y`. A change
that breaks `v1` users gets `v2.0.0` and a new `v2` tag, and `v1` stays where
it was.

## Development

```sh
tests/run.sh            # every test; tests/run.sh download runs a subset
shellcheck -x lib/*.sh ./*/*-artifact.sh tests/run.sh tests/fakes/*
```

The tests run each action's script end to end, with a fake `aws` and `curl`
from `tests/fakes` first on `PATH`. The fakes answer the way the artifact
broker documents. The retry of the token request is tested with the real `curl`
against a small server, which needs `python3`. CI runs the tests on GitHub-hosted runners, along with a
round trip through `uses: ./upload-artifact` and `./download-artifact`. The
real store can only be proven from a private org repo on the CI runners,
because it serves private repos only and this repo is public.
