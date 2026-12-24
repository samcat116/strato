"""Serves WWW as https://github.com to the VM. Prints its port to PORTFILE."""
import functools, http.server, ssl, sys
www, work = sys.argv[1:]
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=www)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(work + "/srv.pem", work + "/srv.key")
server.socket = context.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
with open(work + "/port", "w") as f: f.write(str(server.server_address[1]))
server.serve_forever()
