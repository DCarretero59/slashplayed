#!/usr/bin/env python3
"""The other end of staytest's connection: server.py <port> [seconds without an answer before it hangs up: 60].

Asks twice a second and says when answers stop and start again, so what the app says of itself isn't all there is to
go by. Listens on the link-local address of the Mac's network, prints it for staytest.txt, and talks only to the Mac
itself. Not on loopback: the system shim doesn't count a connection there as the game's, and closes one whose own
address is on no interface but that."""
import re, socket, subprocess, sys, time

port, patience = int(sys.argv[1]), float(sys.argv[2]) if len(sys.argv) > 2 else 60
found = re.search(r"inet6 (fe80::[0-9a-f:]+%en\d+)", subprocess.run(["ifconfig"], capture_output=True, text=True).stdout)
if not found:
    sys.exit("server.py: no network interface with a link-local address")
address = found[1]
listener = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(socket.getaddrinfo(address, port, type=socket.SOCK_STREAM)[0][4])
listener.listen()
print(address, port, flush=True)


def say(text):
    print(time.strftime("%H:%M:%S"), text, flush=True)


while True:
    game, peer = listener.accept()
    if peer[0].split("%")[0] != address.split("%")[0]:
        game.close()
        continue
    game.settimeout(0.5)
    say("connected")
    last, quiet = time.time(), False
    try:
        while time.time() - last < patience:
            game.sendall(b"still there?\n")
            time.sleep(0.5)
            try:
                if not game.recv(4096):
                    break
                if quiet:
                    say(f"answers again, after {time.time() - last:.0f} s")
                last, quiet = time.time(), False
            except TimeoutError:
                if not quiet and time.time() - last > 3:
                    say("no answer any more")
                    quiet = True
        else:
            say(f"hung up: no answer for {patience:.0f} s")
    except OSError as e:
        say(f"lost it: {e}")
    game.close()
    say("closed")
