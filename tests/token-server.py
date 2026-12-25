"""A token endpoint that gives these answers in turn, and then the last one again:

python3 tests/token-server.py 503 200    a status, "hang" for no answer, "half" for half of one

It prints "port" with its port, and then each request that comes in.
"""

import http.server
import sys
import time

answers = sys.argv[1:]


class Token(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        answer = answers.pop(0) if len(answers) > 1 else answers[0]
        print(answer, self.path, flush=True)
        if answer == "hang":
            time.sleep(600)
            return
        body = b"The service is unavailable."
        if answer in ("200", "half"):
            audience = self.path.partition("audience=")[2]
            body = b'{"count":1,"value":"token-for-%s"}' % audience.encode()
        self.send_response(200 if answer == "half" else int(answer))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body[:20] if answer == "half" else body)
        if answer == "half":
            time.sleep(600)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Token)
print("port", server.server_port, flush=True)
server.serve_forever()
