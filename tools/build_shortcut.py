"""Create an optional, portable Shortcuts template. No app-group or host URLs.

Run on a Mac with Shortcuts signing available. Only this fixed, empty workflow
is submitted for Apple signing. The workflow has no network actions. A target
folder MUST be explicitly chosen on the iPhone, never copied from a Mac.
"""
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid
import sys

NAME = '知更鸟收集'


def action(kind, **params):
    return {'WFWorkflowActionIdentifier': 'is.workflow.actions.' + kind,
            'WFWorkflowActionParameters': {**params, 'UUID': str(uuid.uuid4()).upper()}}


def ref(item, label):
    return {'OutputUUID': item['WFWorkflowActionParameters']['UUID'], 'OutputName': label, 'Type': 'ActionOutput'}


def var(identifier):
    return {'Value': identifier, 'WFSerializationType': 'WFTextTokenAttachment'}


def text(value, *attachments):
    indices = [len(value[:i].encode('utf-16-le')) // 2 for i,c in enumerate(value) if c == '\ufffc']
    assert len(indices) == len(attachments)
    return {'Value': {'string': value, 'attachmentsByRange': {
        '{%d, 1}' % index: token for index, token in zip(indices, attachments)}},
        'WFSerializationType': 'WFTextTokenString'}


def workflow():
    # The source is deliberately passed by the automation rather than inferred
    # from potentially private free text. A Text action supplies two lines.
    comment = action('comment', WFCommentActionText='自动化中先建“文本”：第一行应用名称，第二行本次通知，再传给本指令。文件名自动附加毫秒时间戳和随机数。首次用无隐私文字测试，最后一个动作选择“我的 iPhone / 知更鸟 / 待导入”，不要用 iCloud。确认后关掉每次询问和覆盖。')
    contents = action('gettext', WFTextActionText=text('\ufffc\n#知更鸟结束', {'Type': 'ExtensionInput'}))
    rand = action('number.random', WFRandomNumberMinimum=100000000, WFRandomNumberMaximum=999999999)
    current = action('date', WFDateActionMode='Current Date')
    stamp = action('format.date', WFInput=var(ref(current,'日期')),
                   WFDateFormatStyle='Custom', WFDateFormat='yyyyMMddHHmmssSSS')
    rename = action('setitemname', WFInput=var(ref(contents,'文本')),
                    WFName=text('知更鸟-\ufffc-\ufffc.txt',ref(stamp,'格式化后的日期'),ref(rand,'随机数')),
                    WFDontIncludeFileExtension=False)
    save = action('documentpicker.save', WFInput=var(ref(rename,'已重命名的项目')),
                  WFAskWhereToSave=True, WFOverwrite=False)
    return {'WFWorkflowActions':[comment,contents,current,stamp,rand,rename,save],
            'WFWorkflowClientVersion':'2600.0.0', 'WFWorkflowMinimumClientVersion':900,
            'WFWorkflowMinimumClientVersionString':'900','WFWorkflowHasShortcutInputVariables':True,
            'WFWorkflowHasOutputFallback':False,'WFWorkflowInputContentItemClasses':['WFStringContentItem'],
            'WFWorkflowOutputContentItemClasses':[],'WFWorkflowImportQuestions':[],
            'WFWorkflowTypes':[], 'WFQuickActionSurfaces':[],
            'WFWorkflowIcon':{'WFWorkflowIconStartColor': 4271458815,'WFWorkflowIconGlyphNumber':59511}}


def build(path):
    path=Path(path).resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    # Keep the unsigned input beside the destination so system signing can
    # read it even on machines with sandboxed, process-local temp folders.
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        draft=Path(temp)/(NAME+'.shortcut')
        draft.write_bytes(plistlib.dumps(workflow(),fmt=plistlib.FMT_BINARY))
        subprocess.run(['shortcuts','sign','--mode','anyone','--input',str(draft),'--output',str(path)],check=True,timeout=90)
        assert path.stat().st_size > 0


if __name__ == '__main__':
    build(sys.argv[1] if len(sys.argv)>1 else 'dist/'+NAME+'.shortcut')
