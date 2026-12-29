"""核对 M5 定点构建的脱敏日志和 XCUITest 生成的原始 PNG。"""

import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import sys


CAPTURES = {
    'iphone': {
        'testChatPreview': ['standard', 'expanded', 'long'],
        'testCandidatePairingAndOffline': ['pairing', 'offline'],
        'testCandidateWorkspace': ['streaming', 'approval', 'question', 'queue-edit', 'projects'],
    },
    'ipad': {
        'testChatPreview': ['standard', 'long'],
        'testCandidateWorkspace': ['streaming', 'approval', 'keyboard'],
    },
}


def check_logs(logs):
    sensitive = re.compile(
        r'(?i)(?:[?&#](?:wsTicket|token|pairingUrl)=|\b(?:Cookie|Set-Cookie|Authorization):\s*\S+'
        r'|\b(?:Bearer|DPoP)\s+[A-Za-z0-9._~-]{16,}|"(?:access_token|refresh_token)"\s*:\s*"[^"\s]+)'
    )
    counts = {}
    for path in sorted(logs.glob('*.log')):
        text = path.read_text(encoding='utf-8', errors='replace')
        counts[path.name] = sum(bool(sensitive.search(line)) for line in text.splitlines())
    (logs / 'sensitive-counts.json').write_text(json.dumps(counts, indent=2))
    if any(counts.values()):
        raise SystemExit('日志出现疑似敏感字段，仅记录各文件命中行数')
    print('M5_LOGS checked', len(counts), 'sensitive=0')


def collect_png(lane, logs, focus):
    required = {f'{lane}-{scene}' for method, scenes in CAPTURES[lane].items()
                if focus in ('', 'ui', method) for scene in scenes}
    if not required:
        return
    source = logs / 'screenshots'
    output = Path('build/screenshots')
    output.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((source / 'manifest.json').read_text())
    found = {}
    for item in manifest:
        for attachment in item.get('attachments', []):
            name = attachment.get('suggestedHumanReadableName', '').partition('_0_')[0]
            if name not in required:
                continue
            image = source / Path(attachment['exportedFileName']).name
            raw = image.read_bytes()
            if name in found or not raw.startswith(b'\x89PNG\r\n\x1a\n') or raw[12:16] != b'IHDR':
                raise SystemExit(f'截图重复或格式错误 {name}')
            width, height = struct.unpack('>II', raw[16:24])
            if not min(width, height) or (width > height) != (lane == 'ipad'):
                raise SystemExit(f'截图方向异常 {name} {width}x{height}')
            shutil.copyfile(image, output / (name + '.png'))
            found[name] = dict(width=width, height=height, sha256=hashlib.sha256(raw).hexdigest())
            print('M5_SCREENSHOT', name, width, height)
    (logs / 'screenshots.json').write_text(json.dumps(found, indent=2, sort_keys=True))
    missing = required.difference(found)
    if missing:
        raise SystemExit(f'缺失截图 {sorted(missing)}')


if __name__ == '__main__':
    lane, folder, focus = sys.argv[1:]
    logs = Path(folder)
    if lane != 'device':
        collect_png(lane, logs, focus)
    check_logs(logs)
