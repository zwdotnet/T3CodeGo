"""用 libimobiledevice 采集已连接真机的当前画面，原图仅保存在本机 build 目录。"""

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[1]
SCENES = {
    'startup': 'iPad 竖屏启动卡住时截图，正常进入按 s 跳过',
    'version': '侧栏 → 设置 → 关于与诊断，显示版本和构建号',
    'home': '初始页或已连接的项目选择页',
    'settings': '设置中的外观与排版',
    'pairing': '确认电脑页，隐藏链接、二维码和个人信息',
    'projects': '隔离测试项目列表',
    'thread': '普通测试会话与代码',
    'stages': '同一任务的多段回复，保留最终回复底部操作栏',
    'attention': '抽屉顶部的运行中会话和已完成未读会话',
    'read': '读完会话后重新打开抽屉，核对关注栏与项目列表',
    'photos': '一次选择多张测试图片后的草稿缩略图',
    'tool-images': '工具读取测试项目的电脑图片，显示缩略图',
    'send-now': '执行过程下方的排队消息、立即发送按钮与原始附件',
    'streaming': '生成中与工具进度',
    'expanded': '展开过程',
    'reasoning': '点开思考步骤，显示思考内容详情',
    'markdown': '回复中的嵌套列表、粗体、跨行行内代码与时间',
    'images': '同一测试会话内的输入图片与回复缩略图',
    'gallery': '打开第二张图并横滑到第一张，保留底部页码',
    'file': '消息里的测试文档打开后显示预览和存储入口',
    'file-access': '设置中的电脑管理，遮盖设备信息，保留文件读取权限状态',
    'review-turn': '代码审阅 → 差异，选一轮有变更的测试任务',
    'review-patch': '点开变更文件，显示增删行和补丁',
    'review-thread': '切换到整个会话，核对截至轮次和文件统计',
    'review-files': '文件页打开测试目录，显示中文文件名',
    'review-large': '大文件预览，显示大小和截断提示',
    'review-git': 'Git 页，显示测试仓库、当前分支、变更和切换状态',
    'review-trees': '工作树页，显示来源分支和测试目录',
    'review-binding': '确认会话绑定页，保留测试分支与目录，遮盖电脑信息',
    'terminal-read': '会话 → 更多 → 终端，只读查看合成输出与终端尺寸',
    'terminal-interact': '隔离会话开启终端交互，显示尺寸与按键，清空输入',
    'terminal-resume': '短暂断网后重新订阅，核对只读状态和命令执行次数',
    'preview-tabs': '网页预览，显示隔离电脑的合成测试标签',
    'preview-web': '手机直连隔离测试站点，显示同源页，遮盖电脑信息',
    'preview-blocked': '从隔离页面点跨源链接，记录拦截提示',
    'switched': '切回刚才的测试会话，保留原文、草稿和阅读位置',
    'long': '长会话阅读位置',
    'queue': '排队消息编辑',
    'approval': '审批选项',
    'question': '提问与选择',
    'offline': '离线待核对与草稿',
    'keyboard': '键盘与输入栏',
    'new': '新建对话页，使用测试项目',
    'models': '当前测试会话的模型与推理选项',
    'attachments': '脱敏附件预览或上传异常',
}


def candidate():
    project = (ROOT / 'project.yml').read_text(encoding='utf-8')
    version = re.search(r'MARKETING_VERSION: "([0-9.]+)"', project)[1]
    build = re.search(r'CURRENT_PROJECT_VERSION: "([0-9]+)"', project)[1]
    folder = ROOT / 'build' / f'{version}-{build}'
    ipa = folder / 'T3CodeGo-iOS15-TrollStore.ipa'
    checksum = folder / (ipa.name + '.sha256')
    if not ipa.is_file() or not checksum.is_file():
        raise SystemExit(f'请先将候选 IPA 和校验文件放到 {folder}')
    digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
    if checksum.read_text(encoding='utf-8').split()[:1] != [digest]:
        raise SystemExit('候选 IPA 校验失败')
    with zipfile.ZipFile(ipa) as archive:
        info = plistlib.loads(archive.read('Payload/T3CodeGo.app/Info.plist'))
    if (info['CFBundleIdentifier'], info['CFBundleShortVersionString'], info['CFBundleVersion']) != (
            'dev.t3codego.app', version, build):
        raise SystemExit('IPA 与工程的版本或应用标识不同')
    print(f'本机候选 {version}（{build}），请在版本截图中核对实际安装版本。')
    return folder, dict(version=version, build=build, sha256=digest)


def find_tool(tool):
    portable = ROOT / 'build' / 'tools' / 'libimobiledevice'
    return shutil.which(tool) or shutil.which(tool, path=str(portable))


def run(tool, *arguments):
    executable = find_tool(tool)
    if not executable:
        raise SystemExit(f'缺少 libimobiledevice 命令 {tool}')
    try:
        result = subprocess.run([executable, *arguments], capture_output=True, timeout=20, check=True)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
        if tool == 'idevice_id':
            raise SystemExit('无法枚举 USB 设备，请检查 Apple 移动设备服务和连接。') from None
        raise SystemExit(f'{tool} 未完成。请检查 USB 信任、设备解锁和开发者磁盘映像挂载状态。') from None
    return result.stdout.decode('utf-8', errors='replace').strip()


def connected_device():
    devices = run('idevice_id', '-l').splitlines()
    if len(devices) != 1:
        raise SystemExit(f'识别到 {len(devices)} 台 USB 设备，请只连接待验的一台。')
    device = devices[0]
    model = run('ideviceinfo', '-u', device, '-k', 'ProductType')
    system = run('ideviceinfo', '-u', device, '-k', 'ProductVersion')
    if not re.fullmatch(r'(?:iPhone|iPad)\d+,\d+', model) or not re.fullmatch(r'\d+(?:\.\d+)+', system):
        raise SystemExit('未能确认 iPhone 或 iPad 的型号和系统版本')
    print(f'已连接 {model}，系统 {system}')
    return device, dict(model=model, system=system)


def capture(device, scene, folder, package, hardware):
    with tempfile.TemporaryDirectory(dir=folder) as staging:
        image = Path(staging) / 'screen.png'
        run('idevicescreenshot', '-u', device, str(image))
        if not image.is_file():
            raise SystemExit('截图命令未生成文件，请检查设备上的截图服务。')
        raw = image.read_bytes()
    if raw.startswith(b'\x89PNG\r\n\x1a\n'):
        extension = 'png'
    elif raw.startswith((b'MM\x00*', b'II*\x00')):
        extension = 'tiff'
    else:
        raise SystemExit('未获得 PNG 或 TIFF 截图')
    now = datetime.now(timezone.utc)
    path = folder / f'{now:%Y%m%dT%H%M%S%fZ}-{scene}.{extension}'
    with path.open('xb') as target:
        target.write(raw)
    record = dict(source='physical-usb', capturedAt=now.isoformat(), scene=scene,
                  device=hardware, localIPA=package, image=path.name, sha256=hashlib.sha256(raw).hexdigest())
    path.with_suffix('.json').write_text(json.dumps(record, indent=2) + '\n', encoding='utf-8')
    print(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('scenes', nargs='*', metavar='画面', help='按顺序填写 ' + '、'.join(SCENES))
    args = parser.parse_args()
    for scene in args.scenes:
        if scene not in SCENES:
            parser.error('画面名称可用 ' + '、'.join(SCENES))
    folder, package = candidate()
    device, hardware = connected_device()
    if not args.scenes:
        print('连接检查完成。指定画面名后可按提示截图。')
        return
    output = folder / 'device'
    output.mkdir(exist_ok=True)
    print('仅使用脱敏测试内容，隐藏凭据、二维码、通知和真实正文。回车采集当前画面，s 跳过，q 结束。')
    for scene in args.scenes:
        answer = input(SCENES[scene] + ' > ').strip().lower()
        while answer not in ('', 's', 'q'):
            answer = input('请按回车采集当前画面，s 跳过，q 结束 > ').strip().lower()
        if answer == 'q':
            break
        if not answer:
            capture(device, scene, output, package, hardware)


if __name__ == '__main__':
    main()
