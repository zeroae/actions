"""A token endpoint that gives these answers in turn, and then the last one again:

python3 tests/token-server.py 503 200    a status, or "hang" for no answer at all

It prints its port, and then each request that comes in.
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
        self.send_response(int(answer))
        self.end_headers()
        if answer == "200":
            audience = self.path.partition("audience=")[2]
            self.wfile.write(b'{"count":1,"value":"token-for-%s"}' % audience.encode())
        else:
            self.wfile.write(b"The service is unavailable.")

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Token)
print(server.server_port, flush=True)
server.serve_forever()
