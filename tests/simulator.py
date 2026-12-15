"""Smoke test with synthetic input in a new simulator. Never targets a paired phone."""
from pathlib import Path
import json
import os
import plistlib
import sqlite3
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
NAME = 'notifybird'
BUNDLE = 'org.example.notifybirdSmoke'


def run(*cmd, timeout=80, check=True):
    return subprocess.run(cmd, check=check, stdout=subprocess.PIPE, text=True, timeout=timeout).stdout.strip()


def sim(op, *args, **kwargs):
    return run('xcrun', 'simctl', op, *args, **kwargs)


def wait_for(f, seconds=22):
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        if f():
            return
        time.sleep(.15)
    raise TimeoutError('Simulator state did not converge')


def exercise(device, app):
    def stop():
        sim('terminate', device, BUNDLE)
    def launch():
        sim('launch', device, BUNDLE, '-AppleLanguages', '(zh-Hans)', '-AppleLocale', 'zh_CN', timeout=180)
    def screenshot(name):
        if 'NOTIFYBIRD_QA_DIR' in os.environ:
            time.sleep(1.2)
            sim('io', device, 'screenshot', str(Path(os.environ['NOTIFYBIRD_QA_DIR']) / (name + '.png')))
    sim('install', device, str(app))
    data = Path(sim('get_app_container', device, BUNDLE, 'data'))
    drop = data / 'Documents/notify-bird-inbox'
    db = data / 'Library/Application Support/LocalInbox/inbox-v3.sqlite3'
    def count():
        with sqlite3.connect(db.as_uri() + '?mode=ro', uri=True) as conn:
            return conn.execute('SELECT COUNT(*) FROM entry').fetchone()[0]
    launch()
    wait_for(lambda: db.is_file() and drop.is_dir())
    assert count() == 0
    screenshot('first')
    print('PASS: empty inbox on first launch, no sign-in or server configuration')
    stop()
    now = int(time.time() * 1000)
    events = [('微信','温言','明天的评审改到下午两点，请确认时间。'), ('微信','温言','我会把项目资料整理好发给你。'),
              ('QQ','读书会','宁夏：周四一起讨论上周读的那本书吗？'), ('抖音','乐队现场','这个周末一起去听音乐会吗？'),
              ('飞书','项目讨论','请提交这一周的工作计划。'), ('信息','安全提醒','测试验证码 192863，不要告诉他人')]
    def event(i):
        source, title, body = events[i]
        return json.dumps(dict(schema=1, event_id='test-'+str(i), time_ms=now-60000*(i+1),
                               app=source, title=title, body=body), ensure_ascii=False)
    for i in range(len(events)):
        (drop/f'知更鸟-{i}.json').write_text(event(i), encoding='utf8')
    (drop/'知更鸟-测试.txt').write_text('微信\n知澜\n周末要不要一起去图书馆？\n#知更鸟结束\n', encoding='utf8')
    unrelated = drop/'我的文件.txt'
    unrelated.write_text('ignore')
    assert count() == 0
    batch = str(uuid.uuid4()).upper()
    for index in range(1, 101):
        name = drop/f'知更鸟-自检-{batch}-{index}-100.txt'
        name.write_text(f'知更鸟自检\n本机读写\n文件样本 {index}/100\n#知更鸟结束', encoding='utf8')
    launch()
    wait_for(lambda: len(list(drop.iterdir())) == 1)
    assert count() == len(events)+1 and unrelated.read_text()=='ignore'
    print('PASS: 100 cold-start samples verified and removed; user inbox contains only regular test messages')
    screenshot('before-authorization')
    print('PASS: after force termination, cold launch imports TXT and JSON exactly once')
    stop()
    retry, partial = drop/'知更鸟-另一个文件名.json', drop/'知更鸟-写入中.txt'
    retry.write_text(event(0), encoding='utf8')
    partial.write_text('微信\n未完成的写入', encoding='utf8')
    launch()
    wait_for(lambda: not retry.exists())
    assert count()==len(events)+1 and partial.is_file()
    print('PASS: duplicate suppression, Keychain persistence and incomplete file retained')
    for i in range(24):
        (drop/f'知更鸟-批量{i}.txt').write_text('微信\n齐云\n保留内容相同但事件不同的消息。\n#知更鸟结束', encoding='utf8')
    wait_for(lambda: len(list(drop.iterdir())) == 2)
    assert count() == len(events)+25 and partial.is_file()
    # Only extend an existing file, no directory change. Foreground retry
    # must recover it, not a later relaunch or an artificial atomic rename.
    time.sleep(0.55)
    with partial.open('a', encoding='utf8') as f:
        f.write('\n#知更鸟结束')
    wait_for(lambda: not partial.exists())
    assert count()==len(events)+26
    print('PASS: 24 equal messages from separate events and completed partial file collected in foreground')
    stop()
    for candidate in db.parent.glob('inbox-v3.sqlite3*'):
        raw=candidate.read_bytes()
        assert not any(s.encode() in raw for s in ('温言','评审','192863','图书馆','测试验证码','知澜','这个周末'))
    launch()
    time.sleep(1.7)
    assert count()==len(events)+26
    stop()
    print('PASS: no test plaintext in SQLite or its journals; counts stable on relaunch')
    # This batch must produce 100 real inbox rows. Do not count internal probes.
    marker = drop/'知更鸟-测试01.txt'
    marker.write_bytes('微信\n\n#知更鸟结束'.encode())
    for i in range(100):
        path=drop/f'知更鸟-{i+100000000}.txt'
        path.write_text(f'微信\n测试群\n连续通知 {i+1}\n#知更鸟结束',encoding='utf8')
    launch()
    wait_for(lambda: len(list(drop.iterdir())) == 2)
    assert count()==len(events)+126 and marker.stat().st_size == 24 and unrelated.is_file()
    stop()
    print('PASS: 100 distinct regular TXT events after termination, 24-byte empty notification kept for user review')

    # Shortcuts can reuse -2/-3/-4 after the first three files are consumed.
    # Freeze timestamps to prove different payloads do not collide even then.
    names = [drop/f'知更鸟-测试01-{i}.txt' for i in [2,3,4]]
    timestamp = int(time.time())-5
    for batch, expected in [('首批',3), ('锁屏',6), ('锁屏',6)]:
        for i, path in enumerate(names):
            path.write_text(f'微信\n朋友\n{batch}通知 {i}\n#知更鸟结束',encoding='utf8')
            os.utime(path,(timestamp,timestamp))
        launch()
        wait_for(lambda: len(list(drop.iterdir())) == 2)
        assert count()==len(events)+126+expected and marker.stat().st_size==24
        stop()
    print('PASS: reused Shortcuts paths import both batches, replay is idempotent, blank sample untouched')

    # Stage two historical messages with distinct transport identities.
    ancient = int(time.time()) - 730*86400
    txt, js = drop/'知更鸟-往年.txt', drop/'知更鸟-往年.json'
    txt.write_text('微信\n往年记录\n请确认会议时间。\n#知更鸟结束', encoding='utf8')
    js.write_text(json.dumps(dict(schema=1, event_id='prior-year', time_ms=ancient*1000,
                                  app='QQ', title='讨论组', body='讨论时间已经确认。')), encoding='utf8')
    for path in (txt, js):
        os.utime(path, (ancient, ancient))
    launch()
    wait_for(lambda: not txt.exists() and not js.exists())
    assert count() == len(events)+134
    stop()
    launch()
    wait_for(lambda: db.is_file() and count() == len(events)+134)
    time.sleep(1)
    assert count() == len(events)+134
    stop()
    print('PASS: no automatic expiry on a new install, two-year-old TXT and JSON survive relaunch')

    # Manual automation: a single '#' line belongs only to notify-bird- TXT.
    sender_file = drop/'notify-bird-微信-合成发件人-20261215013000.txt'
    other_file = drop/'notify-bird-示例来源--20261215013000-2.txt'
    waiting = drop/'notify-bird-尚未完整.txt'
    fixture = '微信\n临时标题\n合成发件人\n合成正文甲\n合成正文乙\n#'
    fixed = int(time.time())-2
    sender_file.write_text(fixture, encoding='utf8')
    os.utime(sender_file,(fixed,fixed))
    other_file.write_text('示例来源\n标题\n\n完全独立的通知。\n#',encoding='utf8')
    waiting.write_text('QQ\n模拟群聊\n合成发件人\n未写完',encoding='utf8')
    launch()
    wait_for(lambda: not sender_file.exists() and not other_file.exists())
    assert count() == len(events)+136 and waiting.exists() and unrelated.exists()
    stop()
    sender_file.write_text(fixture,encoding='utf8')
    os.utime(sender_file,(fixed,fixed))
    launch()
    wait_for(lambda: not sender_file.exists())
    assert count()==len(events)+136 and waiting.exists()
    stop()
    for candidate in db.parent.glob('inbox-v3.sqlite3*'):
        assert all(word.encode() not in candidate.read_bytes() for word in ('合成发件人','临时标题','合成正文乙',sender_file.name))
    print('PASS: notify-bird four-field TXT cold import, incomplete retained, duplicate replay and no sender or filename plaintext in SQLite')


def main():
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='notifybird-smoke-') as temp:
        run('xcodebuild','-quiet','-project', str(ROOT/'ios/notifybird.xcodeproj'), '-scheme',NAME,
            '-configuration','Debug','-destination','generic/platform=iOS Simulator','-derivedDataPath',temp,
            'CODE_SIGN_IDENTITY=-','PRODUCT_BUNDLE_IDENTIFIER='+BUNDLE, 'build',timeout=300)
        app=Path(temp)/'Build/Products/Debug-iphonesimulator'/f'{NAME}.app'
        info=plistlib.loads((app/'Info.plist').read_bytes())
        assert info['CFBundleIdentifier']==BUNDLE and info['UIFileSharingEnabled'] and info['LSSupportsOpeningDocumentsInPlace']
        assert 'UIBackgroundModes' not in info
        assert info['CFBundleURLTypes'] == [{'CFBundleURLSchemes': ['notifybird-inbox']}]
        assert info['NSAppTransportSecurity']['NSAllowsArbitraryLoads'] and info['NSLocalNetworkUsageDescription']
        assert info['CFBundleDisplayName']==info['CFBundleName']=='知更鸟'
        assert info['CFBundleShortVersionString']=='1.2.14' and info['CFBundleVersion']=='14' and info['NSFaceIDUsageDescription']
        assert not any(app.glob('*.shortcut'))
        share_url = b'https://www.icloud.com/shortcuts/5f3424a05c90479bb994a03b237719f1'
        assert any(share_url in binary.read_bytes() for binary in (app/NAME, app/(NAME+'.debug.dylib')) if binary.is_file())
        assert b'SaveLocalNotice' in (app/'Metadata.appintents/extract.actionsdata').read_bytes()
        print('PASS: 知更鸟 1.2.14, direct iCloud link, no bundled shortcut and intent')
        runtimes=json.loads(sim('list','runtimes','-j'))['runtimes']
        choices=[r for r in runtimes if r['isAvailable'] and '.iOS-' in r['identifier'] and int(r['version'].split('.')[0])>=17]
        if not choices:
            raise SystemExit('Install an iOS 17+ simulator runtime in Xcode first.')
        runtime=max(choices,key=lambda r:tuple(map(int,r['version'].split('.'))))
        kind=next(k['identifier'] for k in runtime['supportedDeviceTypes'] if k['name'].startswith('iPhone '))
        device=sim('create',NAME+'-QA-'+uuid.uuid4().hex[:6],kind,runtime['identifier'])
        try:
            sim('bootstatus',device,'-b',timeout=240)
            exercise(device,app)
        finally:
            sim('shutdown',device,check=False)
            sim('delete',device)


if __name__=='__main__':
    main()
