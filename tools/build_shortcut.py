"""Build a fresh, empty notification shortcut on macOS (requires Shortcuts signing).

Supply the shipping app's bundle ID to target its local Documents container.
No user shortcut, device bookmark or application selections are used as input.
"""
import argparse
import re
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

NAME = '知更鸟-聆听'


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


def notification(field):
    return {'Type': 'TriggerOutput', 'TriggerIdentifier': 'WFNotificationTrigger',
            'Aggrandizements': [{'Type': 'WFPropertyVariableAggrandizement', 'PropertyName': field}]}


def workflow(bundle_id):
    if not re.fullmatch(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', bundle_id):
        raise ValueError('Expected an app bundle identifier')
    # Keep the trigger inside the shortcut. A new identifier and empty selection
    # leave the choice of apps and activation to the importing device.
    trigger = {'WFTriggerIdentifier': 'WFNotificationTrigger', 'WFTriggerUUID': str(uuid.uuid4()).upper(),
               'WFTriggerSerializedParameters': {
                   'SelectedApps': [],
                   'Conditions': {'WFSerializationType': 'WFContentPredicateTableTemplate',
                                  'Value': {'WFActionParameterFilterPrefix': 1,
                                            'WFActionParameterFilterTemplates': [],
                                            'WFContentPredicateBoundedDate': False}}}}
    contents = action('gettext', WFTextActionText=text('\ufffc\n\ufffc\n\ufffc\n\ufffc\n#',
                      *(notification(key) for key in ('App', 'Title', 'Sender', 'Body'))))
    stamp = {'Type': 'CurrentDate', 'Aggrandizements': [
        {'Type': 'WFDateFormatVariableAggrandizement', 'WFDateFormatStyle': 'Custom',
         'WFISO8601IncludeTime': False, 'WFDateFormat': 'MMddHHmmssSSS'}]}
    rename = action('setitemname', WFInput=var(ref(contents, '文本')),
                    WFName=text('notify-bird-\ufffc-\ufffc-\ufffc.txt', notification('App'), notification('Sender'), stamp))
    folder = {'filename': 'notify-bird-inbox', 'displayName': 'notify-bird-inbox', 'fileLocation': {
        'relativeSubpath': 'notify-bird-inbox', 'WFFileLocationType': 'LocalStorage',
        'fileProviderDomainID': 'com.apple.FileProvider.LocalStorage', 'appContainerBundleIdentifier': bundle_id}}
    save = action('documentpicker.save', WFInput=var(ref(rename, '重新命名的项目')),
                  WFAskWhereToSave=False, WFFolder=folder)
    return {'WFWorkflowActions': [contents, rename, save], 'WFWorkflowTriggers': [trigger],
            'WFWorkflowClientVersion': '5114.0.8.3', 'WFWorkflowMinimumClientVersion': 1106,
            'WFWorkflowMinimumClientVersionString': '1106', 'WFWorkflowHasShortcutInputVariables': True,
            'WFWorkflowHasOutputFallback': False, 'WFWorkflowInputContentItemClasses': [
                'WFAppContentItem', 'WFAppStoreAppContentItem', 'WFArticleContentItem', 'WFContactContentItem',
                'WFDateContentItem', 'WFEmailAddressContentItem', 'WFFolderContentItem', 'WFGenericFileContentItem',
                'WFImageContentItem', 'WFiTunesProductContentItem', 'WFLocationContentItem', 'WFDCMapsLinkContentItem',
                'WFAVAssetContentItem', 'WFPDFContentItem', 'WFPhoneNumberContentItem', 'WFRichTextContentItem',
                'WFSafariWebPageContentItem', 'WFStringContentItem', 'WFURLContentItem'],
            'WFWorkflowOutputContentItemClasses': [], 'WFWorkflowImportQuestions': [],
            'WFWorkflowTypes': ['WFWorkflowTypeShowInSearch'], 'WFQuickActionSurfaces': [],
            'WFWorkflowIcon': {'WFWorkflowIconStartColor': -20702977, 'WFWorkflowIconGlyphNumber': 61440}}


def build(path, bundle_id):
    path = Path(path).resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        draft = Path(temp) / 'empty.shortcut'
        draft.write_bytes(plistlib.dumps(workflow(bundle_id), fmt=plistlib.FMT_BINARY))
        signed = Path(temp) / (NAME + '.shortcut')
        subprocess.run(['shortcuts', 'sign', '--mode', 'anyone', '--input', str(draft), '--output', str(signed)],
                       check=True, timeout=90)
        if not signed.read_bytes().startswith(b'AEA1'):
            raise ValueError('Expected a signed Apple archive')
        signed.replace(path)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle-id', required=True)
    parser.add_argument('output', nargs='?', default='dist/' + NAME + '.shortcut')
    args = parser.parse_args()
    build(args.output, args.bundle_id)
