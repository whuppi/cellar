"""Loads the web suite on the booted iPhone simulator many times, ends each load a
few seconds after its first result, and prints everything the machine and the
phone know about a page that was lost. A probe of `probe/iphone-load`; the row's
target is `make probe-load`.

usage: probe_load.py <dart command...> -- <arguments of dart test...>

Env: IOS_SIMULATOR_UDID (the row's phone), CI_ROOT (whuppi/ci's files), and
  SETUP_START_CLOCK    when the row's setup began, from the row's env file
  PROBE_JOB_MINUTES    the job's time limit, counted from there (100)
  PROBE_LOADS          loads at most (40)
  PROBE_FRESH          every so many loads the phone is made new (2)
  PROBE_REPORTS        the folder of the crash reports
  PROBE_TELL_CLOSES    anything: tell the socket's close code outside GitHub too
The first load runs on the phone as the row's setup left it, as in the row. After
that every second load gets the phone erased, booted and proven again: the lost
load was the first on its phone, as every load of a row is.

How a page can lose its one socket, and what tells the ways apart (measured on iOS
27.2 with a small page):
  reloaded or left            code 1001, and Safari starts a new load of the page
  page process gone           code 1006, Safari says that it terminated, and why
  network process gone        code 1006, the page's process lives, the other is new
  Safari gone                 code 1006, and no MobileSafari among the processes
  a dropped socket            code 1006, and every one of them lives on
A page that is busy for long, and a Safari in the background, keep the socket."""
import glob
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

cut = sys.argv.index('--')
DART, ARGS = sys.argv[1:cut], sys.argv[cut + 1:]
UDID, ROOT = os.environ['IOS_SIMULATOR_UDID'], os.environ['CI_ROOT']
LOADS = int(os.environ.get('PROBE_LOADS', 40))
FRESH = int(os.environ.get('PROBE_FRESH', 2))
REPORTS = os.environ.get('PROBE_REPORTS') or os.path.expanduser('~/Library/Logs/DiagnosticReports')
PAGE = 'com.apple.WebKit.WebContent'
# The row ends its target a minute before the job's limit.
END = float(os.environ.get('SETUP_START_CLOCK') or time.time()) + float(os.environ.get('PROBE_JOB_MINUTES', 100)) * 60 - 60
# A load may take seven minutes, and the evidence of a lost page four.
LAST = 12 * 60


def say(text=''):
    print(text, flush=True)


def group(title, text):
    say(f'::group::{title}')
    say(text.rstrip() or '(nothing)')
    say('::endgroup::')


def run(*command, limit=60):
    """What [command] printed; a command that does not end or cannot start says so."""
    try:
        done = subprocess.run(command, capture_output=True, text=True, errors='replace', timeout=limit)
        return done.stdout + (f'\n(exit {done.returncode}) {done.stderr[-600:]}' if done.returncode else '')
    except subprocess.TimeoutExpired:
        return f'(no end in {limit} s: {" ".join(command)[:120]})'
    except OSError as error:
        return f'({error})'


def clock(at):
    return time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(at))


def left():
    return END - time.time()


def web_processes():
    """Safari, its page and network processes, and the script that opened the page."""
    rows = run('ps', '-Ao', 'pid,etime,time,%cpu,rss,args', limit=20).split('\n')
    names = ('MobileSafari', 'com.apple.WebKit', 'phone_browser.sh')
    kept = [row for row in rows if any(name in row for name in names) and 'launchd' not in row]
    return '\n'.join(re.sub(r'/\S*/', '', row)[:120] for row in kept) or '(none)'


def tell_closes():
    """Makes the test runner print the code its socket to the page closed with. It
    keeps that code to itself. Only in the pub cache of a machine that is thrown
    away, or of whoever asks for it."""
    if not (os.environ.get('GITHUB_ACTIONS') or os.environ.get('PROBE_TELL_CLOSES')):
        return say('the close code is not told here')
    config = '.dart_tool/package_config.json'
    if not os.path.exists(config):
        say(run(*DART, 'pub', 'get', limit=300)[-300:])
    with open(config) as opened:
        root = next(p['rootUri'] for p in json.load(opened)['packages'] if p['name'] == 'web_socket')
    file = root.removeprefix('file://') + '/lib/src/io_web_socket.dart'
    with open(file) as opened:
        source = opened.read()
    seam = '      onDone: () {\n'
    if 'PROBE socket' not in source:
        if source.count(seam) != 1:
            return say(f'::error::probe: {file} is not as expected, the close code is not told')
        with open(file, 'w') as opened:
            opened.write(source.replace(seam, seam + "        io.stderr.writeln('PROBE socket closed at ${DateTime.now()}, "
                                              "code ${_webSocket.closeCode}, reason [${_webSocket.closeReason}]');\n"))
    # The runner is compiled once and kept: it is compiled again with the line.
    for kept in glob.glob('.dart_tool/pub/bin/test/*'):
        os.remove(kept)
    say('the runner tells the close code of its socket')


def busiest():
    rows = run('ps', '-Ao', 'pid,etime,time,%cpu,rss,comm', '-r', limit=20).split('\n')
    return '\n'.join(row[:170] for row in rows[:11])


def machine():
    pressure = [l for l in run('memory_pressure', limit=20).split('\n') if 'free percentage' in l]
    return '\n'.join([
        f'== {time.strftime("%H:%M:%S")}, load {" ".join("%.1f" % x for x in os.getloadavg())}, '
        f'{" ".join(pressure)}, {run("sysctl", "-n", "vm.swapusage", limit=20).strip()}',
        busiest(),
        web_processes(),
        ' '.join(run('vm_stat', limit=20).replace('Pages ', '').split('\n')[1:]),
    ])


class Watch(threading.Thread):
    """Samples the machine, and saves the phone's screen, every ten seconds: a lost
    page is over when somebody looks."""

    def __init__(self, number):
        super().__init__(daemon=True)
        self.number, self.samples, self.shots, self.loads = number, [], [], []
        self.over = threading.Event()

    def run(self):
        while not self.over.is_set():
            self.loads.append(os.getloadavg()[0])
            self.samples.append(machine())
            shot = f'test-results/ios-simulator-load-{self.number}-{time.strftime("%H%M%S", time.gmtime())}.png'
            run('xcrun', 'simctl', 'io', UDID, 'screenshot', shot, limit=20)
            if os.path.exists(shot):
                self.shots.append(shot)
            while len(self.shots) > 4:
                os.remove(self.shots.pop(0))
            self.over.wait(10)

    def end(self):
        self.over.set()
        self.join(90)


def phone_log(since, predicate, limit=120):
    return run('xcrun', 'simctl', 'spawn', UDID, 'log', 'show', '--start', clock(since), '--style', 'compact',
               '--info', '--predicate', predicate, limit=limit)


def reports():
    return set(glob.glob(f'{REPORTS}/{PAGE}*')) | set(glob.glob(f'{REPORTS}/JetsamEvent*'))


PAGES = ('process == "MobileSafari" AND subsystem == "com.apple.WebKit" AND (eventMessage CONTAINS "WebProcessProxy::didFinishLaunching" OR '
         'eventMessage CONTAINS "ProcessDidTerminate" OR eventMessage CONTAINS "ProcessTermination" OR '
         'eventMessage CONTAINS "processDidTerminate" OR eventMessage CONTAINS "didClose" OR '
         'eventMessage CONTAINS "nresponsive" OR eventMessage CONTAINS "didExceed" OR '
         'eventMessage CONTAINS "didStartProvisionalLoad" OR eventMessage CONTAINS "didCommitLoad" OR '
         'eventMessage CONTAINS "NetworkProcessProxy" OR eventMessage CONTAINS "eload" OR '
         'eventMessage CONTAINS "applicationDidEnterBackground")')


def lives(text):
    """Each page process of the phone's log: when it was up, when it ended and why."""
    seen = {}
    for line in text.split('\n'):
        at, pid = re.match(r'\S+ (\d\d:\d\d:\d\d\.\d+)', line), re.search(r'PID=(\d+)\]', line)
        if not at or not pid or pid[1] == '0':
            continue
        life = seen.setdefault(pid[1], {})
        if 'didFinishLaunching' in line:
            life.setdefault('up', at[1])
        reason = re.search(r'reason=(\w+)', line)
        if 'didClose' in line or reason:
            life.setdefault('end', at[1])
        if reason:
            life['reason'] = reason[1]
    return seen


def keep_evidence(number, end, since, watch, before, alive):
    say(f'::error::probe: load {number}: {end}; what is known of it follows')
    group(f'load {number}: the web processes at the moment it ended', alive)
    pages = phone_log(since, PAGES)
    group(f'load {number}: what Safari says of its page processes', pages)
    known = lives(pages)
    for pid, life in known.items():
        say(f'page process {pid}: up {life.get("up", "?")}, end {life.get("end", "-")}, reason {life.get("reason", "-")}')
    # With no page process gone, what is said of those that live, and of Safari.
    gone = [p for p, life in known.items() if 'end' in life]
    safari = re.findall(r'^\s*(\d+) .*MobileSafari', '\n'.join([*watch.samples, alive]), re.M)
    for pid in gone or [*list(known)[:2], *dict.fromkeys(safari)][:4]:
        system = ' OR '.join(f'process == "{name}"' for name in
                             ('runningboardd', 'launchd_sim', 'ReportCrash', 'osanalyticshelper', 'kernel', 'SpringBoard'))
        about = f'eventMessage CONTAINS "{pid}" AND NOT eventMessage CONTAINS "cs_flags" AND ({system})'
        group(f'load {number}: the phone about {pid}', phone_log(since, about)[-20000:])
        group(f'load {number}: this Mac about {pid}',
              run('log', 'show', '--start', clock(since), '--style', 'compact', '--info', '--predicate', about,
                  limit=180)[-20000:])
        group(f'load {number}: the last words of {pid}',
              '\n'.join(phone_log(since, f'processID == {pid}').split('\n')[-80:]))
    group(f'load {number}: this Mac and its busiest processes, every ten seconds', '\n\n'.join(watch.samples))
    until = time.time() + 90
    new = reports() - before
    while time.time() < until and not any(PAGE in file for file in new):
        time.sleep(3)
        new = reports() - before
    time.sleep(3)
    new = sorted(reports() - before)
    say(f'load {number}: {len(new)} new reports: {[os.path.basename(file) for file in new]}')
    for file in new:
        with open(file, errors='replace') as opened:
            group(f'load {number}: {os.path.basename(file)}', opened.read())
        # macOS keeps 25 reports of one program and then writes no more.
        os.makedirs('test-results/reports', exist_ok=True)
        os.replace(file, f'test-results/reports/{os.path.basename(file)}')
    say(f'load {number}: the screens, newest last (UTC): {watch.shots}')


def fresh_phone():
    """Whether the phone, erased and booted, showed a page of this machine."""
    say('the phone is erased, booted and proven again')
    begun = time.time()
    for step, limit in ((['shutdown', UDID], 120), (['erase', UDID], 180), (['bootstatus', UDID, '-b'], 600)):
        out = run('xcrun', 'simctl', *step, limit=limit)
        if '(exit' in out or '(no end' in out:
            say(f'simctl {step[0]}: {out[-300:]}')
    # The proof gets the row's ten minutes, or what is left before the last load.
    limit = int(max(60, min(600, left() - LAST)))
    os.environ['IOS_SIMULATOR_PAGE_LIMIT'] = str(limit)
    proof = run('bash', f'{ROOT}/actions/capabilities/ios-simulator/prove_safari_page.sh', limit=limit + 60)
    drawn = re.search(r'loaded and drew the page after \d+s', proof)
    if drawn:
        say(f'the phone is ready after {time.time() - begun:.0f} s; {drawn[0]}')
    else:
        why = [line for line in proof.split('\n') if 'did not show a page' in line]
        say(f'NO PAGE after {time.time() - begun:.0f} s, so no load on this phone: {(why or [proof[-300:]])[0]}')
    return drawn is not None


def load(number, fresh):
    before, since = reports(), time.time()
    out = f'test-results/probe-{number}.log'
    watch = Watch(number)
    watch.start()
    with open(out, 'w') as sink:
        process = subprocess.Popen([*DART, 'test', *ARGS], stdout=sink, stderr=subprocess.STDOUT, start_new_session=True)
    end = 'NO ANSWER'
    while time.time() - since < 420:
        with open(out, errors='replace') as said:
            text = said.read()
        if 'Timed out' in text:
            end = 'NEVER LOADED'
        elif 'Failed to load' in text or 'Connection closed' in text:
            end = 'LOST'
        elif re.search(r'^(::group::)?(✅|❌|❎)', text, re.M) or re.search(r'\+[1-9]\d*[ :]', text):
            end = 'loaded'
        elif process.poll() is not None:
            end = f'ENDED {process.returncode}'
        if end != 'NO ANSWER':
            break
        time.sleep(0.5)
    took = time.time() - since
    alive = web_processes()
    time.sleep(3)
    for word, limit in ((signal.SIGTERM, 40), (signal.SIGKILL, 10)):
        try:
            os.killpg(process.pid, word)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            process.wait(limit)
            break
        except subprocess.TimeoutExpired:
            pass
    watch.end()
    with open(out, errors='replace') as said:
        closes = [row for row in said.read().split('\n') if 'PROBE socket' in row]
    line = (f'LOAD {number} ({"first" if fresh else "later"} on its phone): {end} after {took:.0f} s, '
            f'load average up to {max(watch.loads):.1f}')
    say(line)
    if end != 'loaded':
        say(f'  its socket: {closes or "no close was told"}')
    if end == 'loaded':
        known = lives(phone_log(since, PAGES))
        say(f'  its page processes: ' + ', '.join(f'{pid} up {life.get("up", "?")}' for pid, life in list(known.items())[:3]))
        for shot in watch.shots:
            os.remove(shot)
    else:
        with open(out, errors='replace') as said:
            group(f'load {number}: what dart test said', said.read()[-6000:])
        keep_evidence(number, end, since, watch, before, alive)
    run('xcrun', 'simctl', 'terminate', UDID, 'com.apple.mobilesafari')
    return line


def main():
    os.makedirs('test-results', exist_ok=True)
    group('this machine', '\n'.join([
        run('sw_vers'), run('sysctl', '-n', 'hw.model', 'hw.ncpu', 'hw.memsize'), run('xcodebuild', '-version'),
        'crash reports: ' + run('launchctl', 'list').count('ReportCrash').__str__() + ' ReportCrash jobs, dialog '
        + run('defaults', 'read', 'com.apple.CrashReporter')[:300], machine()]))
    tell_closes()
    say(f'{LOADS} loads at most, a new phone every {FRESH}, {left() / 60:.0f} minutes left')
    told, unready = [], 0
    for number in range(1, LOADS + 1):
        fresh = number % FRESH == 1
        # The row starts nothing on a phone that shows no page, so neither do these.
        ready = not fresh or number == 1
        if not ready and left() < LAST + 6 * 60:
            ready, fresh = True, False
        while not ready and left() > LAST:
            ready = fresh_phone()
            unready += not ready
        if not ready or left() < LAST:
            say(f'no time for load {number}: {left() / 60:.0f} minutes left')
            break
        told.append(load(number, fresh))
    lost = [line for line in told if ': loaded' not in line]
    say('\n'.join(['', '=== The loads ===', *told]))
    for kind in ('first', 'later'):
        of = [line for line in told if f'({kind} on its phone)' in line]
        say(f'{kind} loads: {len(of)}, page lost {sum(": LOST" in line for line in of)}, '
            f'never loaded {sum(": NEVER LOADED" in line for line in of)}, '
            f'loaded {sum(": loaded" in line for line in of)}')
    say(f'{unready} times a new phone showed no page')
    # A failed row uploads the screens of test-results/.
    sys.exit(1 if lost else 0)


main()
