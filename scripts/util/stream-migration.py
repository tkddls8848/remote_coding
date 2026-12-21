"""Stream selected migration data over SSH without writing payloads locally.

Use only after verifying the source and destination. No code-agent profiles or
cron files are included. The caller's SSH config provides source authentication.
"""
import argparse
import subprocess


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True)
    parser.add_argument("--destination", required=True)
    parser.add_argument("--identity", required=True)
    parser.add_argument("--kind", choices=["app", "app-final", "caddy"], required=True)
    args = parser.parse_args()
    for host in (args.source, args.destination):
        if not host or any(c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@.-" for c in host):
            parser.error("Invalid SSH destination")
    if args.source == args.destination:
        parser.error("Source and destination must differ")
    source_command = {
        "app": "tar czf - --warning=no-file-changed -C /srv/stock-chatbot storage .env requirements.lock.txt",
        "app-final": "tar czf - -C /srv/stock-chatbot storage .env requirements.lock.txt",
        "caddy": "sudo -n tar czf - -C / etc/caddy var/lib/caddy",
    }[args.kind]
    destination_command = {
        "app": "set -e\nsudo -n install -d -o ubuntu -g ubuntu -m 0750 /srv/stock-chatbot\numask 077\ntar xzf - -C /srv/stock-chatbot\nchmod 600 /srv/stock-chatbot/.env",
        "app-final": "set -e\numask 077\nmkdir /srv/stock-chatbot/.migration-final\ntar xzf - -C /srv/stock-chatbot/.migration-final\nchmod 600 /srv/stock-chatbot/.migration-final/.env",
        "caddy": "set -e\nsudo -n install -d -m 0700 /var/lib/migration-caddy\nsudo -n tar xzf - -C /var/lib/migration-caddy",
    }[args.kind]
    base = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]
    with subprocess.Popen(base + [args.source, source_command], stdout=subprocess.PIPE) as source:
        with subprocess.Popen(base + ["-i", args.identity, "-o", "IdentitiesOnly=yes", args.destination,
                                      destination_command], stdin=source.stdout) as destination:
            source.stdout.close()
            destination_code = destination.wait()
        source_code = source.wait()
    # Exit 1 from tar may indicate live files changed. It is allowed only for
    # the initial app copy; the caller must freeze writes and repeat at cutover.
    print(f"{args.kind}: source={source_code}, destination={destination_code}")
    if destination_code or source_code:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
