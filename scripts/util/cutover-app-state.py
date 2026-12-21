"""Run on the verified host via SSH; never transfers credentials or cron jobs."""
import argparse
import subprocess
from pathlib import Path

TIMERS = ['stock-chatbot-polymarket-refresh.timer', 'stock-chatbot-newsletter.timer', 'polymarket-shorts.timer']
JOBS = ['stock-chatbot-polymarket-' + s + '.service' for s in ('refresh', 'annotate', 'brief', 'trending')]
JOBS += ['stock-chatbot-newsletter.service', 'polymarket-shorts.service']
SERVICES = ['stock-chatbot.service', 'stock-chatbot-web.service', 'caddy.service']


def run(*args):
    return subprocess.run(args, check=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('action', choices=['freeze', 'activate-data', 'start', 'disable'])
    p.add_argument('--expected-ip', required=True)
    args = p.parse_args()
    addresses = subprocess.check_output(['hostname', '-I'], text=True).split()
    if args.expected_ip not in addresses:
        raise SystemExit('Wrong host; refusing change')
    if args.action == 'freeze':
        run('sudo', '-n', 'systemctl', 'stop', *TIMERS)
        for job in JOBS:
            state = subprocess.check_output(['systemctl', 'show', job, '-p', 'ActiveState', '--value'], text=True).strip()
            if state not in ('inactive', 'failed'):
                raise SystemExit('Job still running: ' + job + '; finish it before freeze')
        run('sudo', '-n', 'systemctl', 'stop', *SERVICES)
        print('APP_WRITERS_STOPPED')
    elif args.action == 'activate-data':
        root = Path('/srv/stock-chatbot')
        staged = root / '.migration-final'
        for item in ('storage', '.env', 'requirements.lock.txt'):
            if not (staged / item).exists():
                raise SystemExit('Incomplete final stage')
        for service in SERVICES[:2]:
            state = subprocess.check_output(['systemctl', 'show', service, '-p', 'ActiveState', '--value'], text=True).strip()
            if state not in ('inactive', 'failed'):
                raise SystemExit('Destination still writing')
        (root / 'storage').rename(root / '.migration-initial-storage')
        (staged / 'storage').rename(root / 'storage')
        run('install', '-m', '0600', str(staged / '.env'), str(root / '.env'))
        run('install', '-m', '0644', str(staged / 'requirements.lock.txt'), str(root / 'requirements.lock.txt'))
        print('FINAL_DATA_ACTIVATED')
    elif args.action == 'start':
        # The source already ran today's jobs. Avoid duplicate catch-up posts
        # when Persistent timers are enabled for the first time on this host.
        run('sudo', '-n', 'install', '-d', '-m', '0755', '/var/lib/systemd/timers')
        for timer in TIMERS:
            run('sudo', '-n', 'touch', '/var/lib/systemd/timers/stamp-' + timer)
        run('sudo', '-n', 'systemctl', 'enable', '--now', *SERVICES, *TIMERS)
    elif args.action == 'disable':
        run('sudo', '-n', 'systemctl', 'disable', *SERVICES, *TIMERS)


if __name__ == '__main__':
    main()
