"""Odbiornik webhooków dla testów: fake_webhook.py PLIK_WIADOMOŚCI PLIK_PORTU. Ścieżka /blad zwraca 500."""
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        failing = self.path == "/blad"
        if not failing:
            with open(sys.argv[1], "a", encoding="utf-8") as file:
                file.write(f"{self.path} {self.headers.get('Priority', '-')} {body}\n")
        self.send_response(500 if failing else 200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(sys.argv[2], "w", encoding="utf-8") as port_file:
    port_file.write(str(server.server_port))
server.serve_forever()
