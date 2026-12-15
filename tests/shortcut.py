"""Check the actual signed shortcut offline, not just the Python template."""
import argparse
import plistlib
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
from build_shortcut import workflow


def signed_workflow(path):
    # Shortcuts signs an Apple Archive. Use the embedded public key to check
    # payload integrity. Trust of the certificate chain is up to iOS on import.
    data = path.read_bytes()
    assert data[:4] == b'AEA1'
    header = plistlib.loads(data[12:12 + int.from_bytes(data[8:12], 'little')])
    certificate = header['SigningCertificateChain'][0]
    run = subprocess.check_output
    key = run(['openssl', 'x509', '-inform', 'der', '-noout', '-pubkey'], input=certificate)
    public = run(['openssl', 'pkey', '-pubin', '-outform', 'der'], input=key)[-65:]
    assert public[0] == 4
    archive = run(['aea', 'decrypt', '-sign-pub-value', 'hex:' + public.hex(), '-i', str(path)])
    assert run(['aa', 'list'], input=archive).strip() == b'Shortcut.wflow'
    return plistlib.loads(archive[archive.index(b'bplist00'):])


def normalized(item):
    # Signing updates the Shortcuts client version. UUIDs are generated fresh,
    # but each operation must still reference the previous operation's output.
    item.pop('WFWorkflowClientVersion')
    trigger, = item['WFWorkflowTriggers']
    assert trigger['WFTriggerIdentifier'] == 'WFNotificationTrigger'
    assert trigger['WFTriggerSerializedParameters']['SelectedApps'] == []
    trigger.pop('WFTriggerUUID')
    previous = None
    for action in item['WFWorkflowActions']:
        params = action['WFWorkflowActionParameters']
        if previous:
            assert params['WFInput']['Value'].pop('OutputUUID') == previous
        previous = params.pop('UUID')
    return item


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('shortcut', type=Path, help='Signed .shortcut downloaded from the iCloud share')
    parser.add_argument('--listen-share', action='store_true', help='Audit the shared 知更鸟-聆听 shortcut')
    args = parser.parse_args()
    item = signed_workflow(args.shortcut)
    save = item['WFWorkflowActions'][-1]['WFWorkflowActionParameters']
    location = save['WFFolder']['fileLocation']
    # The shared shortcut may include a machine-specific folder reference.
    # Only compare the portable local destination, not that opaque reference.
    location.pop('crossDeviceItemID', None)
    expected = workflow(location['appContainerBundleIdentifier'])
    if args.listen_share:
        expected['WFWorkflowTypes'].insert(0, 'Watch')
    assert location['relativeSubpath'] == 'notify-bird-inbox'
    assert normalized(item) == normalized(expected)
    print('PASS: signed notification template, empty app selection, local notify-bird-inbox (not a write test)')
