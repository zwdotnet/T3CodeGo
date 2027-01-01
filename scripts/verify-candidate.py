"""核对候选定点构建的脱敏日志和 XCUITest 生成的原始 PNG。"""

import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import sys


TOOLS = ['terminal-read', 'terminal-interact', 'preview-tabs', 'preview-web', 'preview-blocked']
REVIEW = ['review-turn', 'review-patch', 'review-thread', 'review-files',
          'review-large', 'review-git', 'review-trees', 'review-binding']
CAPTURES = {
    'iphone': {
        'testCandidateDeveloperTools': TOOLS,
        'testCandidateCodeReview': REVIEW,
        'testCandidateNotifications': ['notification-request', 'notification-settings'],
        'testCandidateAttention': ['stages', 'attention'],
        'testCandidateSidebarActivity': ['sidebar-running', 'sidebar-read'],
        'testCandidateQueuedAttachments': ['picker', 'photos', 'draft-preview'],
        'testCandidateMedia': ['media', 'second', 'first', 'inline', 'document'],
        'testChatPreview': ['standard', 'expanded', 'long'],
        'testCandidateChatLayout': ['conversation', 'process', 'reasoning-detail'],
        'testCandidateConversation': ['full-image', 'thinking'],
        'testCandidateChatMarkdown': ['markdown', 'effort'],
        'testCandidatePairingAndOffline': ['pairing', 'offline'],
        'testCandidateWorkspace': ['streaming', 'approval', 'question', 'queue-edit', 'models', 'projects'],
        'testCandidateHomeAndSettings': ['home', 'settings'],
        'testCandidateNewThread': ['new', 'empty-thread'],
    },
    'ipad': {
        'testCandidateDeveloperTools': TOOLS,
        'testCandidateCodeReview': REVIEW,
        'testCandidateNotifications': ['notification-request', 'notification-settings'],
        'testCandidateAttention': ['attention', 'read'],
        'testCandidateSidebarActivity': ['sidebar-running', 'sidebar-read'],
        'testCandidateQueuedAttachments': ['before-queue', 'running', 'send-now'],
        'testCandidateMedia': ['media', 'document', 'export'],
        'testChatPreview': ['standard', 'long'],
        'testCandidateWorkspace': ['streaming', 'approval'],
        'testCandidateChatLayout': ['conversation', 'process'],
        'testCandidateConversation': ['thinking'],
        'testCandidateKeyboard': ['keyboard'],
    },
}

PANELS = {'testCandidateHomeAndSettings', 'testCandidateNewThread', 'testCandidateKeyboard'}
FOCUSED_ONLY = {'testCandidateMedia', 'testCandidateAttention', 'testCandidateQueuedAttachments',
                'testCandidateSidebarActivity', 'testCandidateNotifications', 'testCandidateCodeReview',
                'testCandidateDeveloperTools'}


def capture_methods(lane, focus):
    chat = {'testCandidateConversation', 'testCandidateChatMarkdown', 'testCandidateChatLayout'}
    if focus in ('chat', 'layout'):
        selected = chat.copy() if focus == 'chat' else {'testCandidateChatLayout'}
        if lane == 'iphone':
            selected.add('testChatPreview')
        return [method for method in CAPTURES[lane] if method in selected]
    return [method for method in CAPTURES[lane]
            if focus == method or (focus in ('', 'ui') and method not in chat and method not in FOCUSED_ONLY)
            or (focus == 'panels' and method in PANELS)]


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


def png_orientation(raw):
    # XCUIScreen 会保留竖屏像素，在 PNG 的 eXIf 块中记录横屏方向。
    offset = 8
    while offset + 12 <= len(raw):
        length, kind = struct.unpack_from('>I4s', raw, offset)
        start = offset + 8
        offset = start + length + 4
        if kind != b'eXIf':
            continue
        tiff = raw[start:start + length]
        order = {b'MM\x00*': '>', b'II*\x00': '<'}.get(tiff[:4])
        if not order:
            raise ValueError('PNG 的 EXIF 字节序无效')
        directory, = struct.unpack_from(order + 'I', tiff, 4)
        count, = struct.unpack_from(order + 'H', tiff, directory)
        for index in range(count):
            entry = directory + 2 + 12 * index
            tag, field, size, value = struct.unpack_from(order + 'HHIH', tiff, entry)
            if tag == 0x0112:
                if field != 3 or size != 1 or value not in range(1, 9):
                    raise ValueError('PNG 的 EXIF 方向无效')
                return value
        break
    return 1


def collect_png(lane, logs, focus):
    required = {f'{lane}-{scene}' for method in capture_methods(lane, focus) for scene in CAPTURES[lane][method]}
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
            orientation = png_orientation(raw)
            if orientation in (5, 6, 7, 8):
                width, height = height, width
            if not min(width, height) or (width > height) != (lane == 'ipad'):
                raise SystemExit(f'截图方向异常 {name} {width}x{height}')
            shutil.copyfile(image, output / (name + '.png'))
            found[name] = dict(width=width, height=height, orientation=orientation,
                               sha256=hashlib.sha256(raw).hexdigest())
            print('M5_SCREENSHOT', name, width, height)
    (logs / 'screenshots.json').write_text(json.dumps(found, indent=2, sort_keys=True))
    missing = required.difference(found)
    if missing:
        raise SystemExit(f'缺失截图 {sorted(missing)}')


if __name__ == '__main__':
    lane, folder, focus = sys.argv[1:]
    if folder == '--methods':
        methods = capture_methods(lane, focus)
        if not methods:
            raise SystemExit(f'{lane} 没有匹配的界面用例 {focus}')
        print(*methods, sep='\n')
        raise SystemExit(0)
    logs = Path(folder)
    check_logs(logs)
    if lane != 'device':
        collect_png(lane, logs, focus)
