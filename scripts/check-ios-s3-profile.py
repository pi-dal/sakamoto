#!/usr/bin/env python3
"""Run iOS settings sync against a loopback SigV4 endpoint on a disposable simulator."""
import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from s3_test_endpoint import SignedFixtureEndpoint

fixtures = Path(sys.argv[1]).resolve()
sim = os.environ['SAKAMOTO_TEST_SIMULATOR']
ctl = ['xcrun', 'simctl']
app = next(Path('ios/build/mobile-recovery/Build/Products/Debug-iphonesimulator').glob('*.app'))
subprocess.run([*ctl, 'install', sim, app], check=True)


def documents():
    container = subprocess.check_output([*ctl, 'get_app_container', sim, 'com.pidal.sakamoto', 'data'], text=True)
    return Path(container.strip()) / 'Documents'


docs = documents()
docs.mkdir(exist_ok=True)
objects = {
    '/fixture/conf-local/sources-v1.json': json.dumps({
        'version': 1,
        'main_conf': 'conf/server.conf',
        'files': {
            'conf/server.conf': '[General]\nbypass-system = true\n[Rule]\nDOMAIN,server-only.example,DIRECT\nFINAL,PROXY\n',
        },
    }).encode(),
}
etags = {'/fixture/conf-local/sources-v1.json': '"server-seed-1"'}
applied_mutations = set()
receipts = {
    'conf_e2e': {'puts': [], 'stale_etag_blocked': False, 'custom_merged_uploaded': False},
    'conf_local': {'puts': 0},
}


class Endpoint(SignedFixtureEndpoint):
    def _apply_conf_mutations(self):
        path = '/fixture/conf-conflict/sources-v1.json'
        if self.path != path or path not in objects:
            return
        docs = documents()
        for idx, domain in [(1, 'cloud-v1.example'), (2, 'cloud-v2.example'), (3, 'cloud-v3.example'), (4, 'cloud-v4.example')]:
            marker = f's3-conf-mutate-{idx}'
            if marker not in applied_mutations and (docs / marker).exists():
                applied_mutations.add(marker)
                payload = json.loads(objects[path].decode())
                payload['files']['conf/imported.conf'] = (
                    f'[General]\ndns-server = 192.0.2.53\ninclude = nested/leaf.conf\n'
                    f'[Rule]\nDOMAIN,{domain},PROXY\nFINAL,DIRECT\n'
                )
                objects[path] = json.dumps(payload, separators=(',', ':')).encode()
                etags[path] = f'"cloud-mut-{idx}"'
                if idx == 2:
                    receipts['conf_e2e']['stale_etag_blocked'] = True

    def do_GET(self):
        if not self.authentic(b''):
            return
        self._apply_conf_mutations()
        if self.path not in objects:
            self.send_error(404)
            return
        prefix = self.path.split('/')[2]
        if prefix not in {'conf-conflict', 'conf-local'}:
            docs = documents()
            if (docs / 's3-restart').exists():
                assert prefix == 'control'
                receipts['cold_start_signed_get'] = True
            elif (docs / 's3-after-rejection').exists():
                assert prefix == 'control'
                receipts['same_session_signed_get'] = True
            else:
                (docs / ('s3-waiting-' + prefix)).touch()
                for _ in range(400):
                    if (docs / ('s3-release-' + prefix)).exists():
                        break
                    time.sleep(.05)
        self.send_response(200)
        if prefix == 'conf-conflict' and self.path in etags:
            assert self.headers.get('Accept-Encoding') == 'identity', self.headers.get('Accept-Encoding')
            self.send_header('ETag', 'W/' + etags[self.path])
        else:
            self.send_header('ETag', etags.get(self.path, '"fixture"'))
        self.end_headers()
        try:
            self.wfile.write(objects[self.path])
        except (BrokenPipeError, ConnectionResetError, ssl.SSLEOFError):
            pass

    def do_PUT(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        if not self.authentic(body):
            return
        prefix = self.path.split('/')[2]
        digest = hashlib.sha256(body).hexdigest()
        if prefix == 'conf-conflict':
            parsed = json.loads(body.decode())
            assert not any(k.startswith('conf/conf/') for k in parsed.get('files', {})), parsed
            if self.path in objects:
                expected_etag = etags[self.path]
                assert self.headers['If-Match'] == expected_etag, (self.headers['If-Match'], expected_etag)
            else:
                assert self.headers['If-None-Match'] == '*'
            next_etag = f'"conf-put-{len(receipts["conf_e2e"]["puts"]) + 1}"'
            etags[self.path] = next_etag
            objects[self.path] = body
            imported_body = parsed.get('files', {}).get('conf/imported.conf', '')
            if 'device-v3.example' in imported_body and 'cloud-v4.example' in imported_body:
                receipts['conf_e2e']['custom_merged_uploaded'] = True
            receipts['conf_e2e']['puts'].append({
                'etag': next_etag,
                'main_conf': parsed.get('main_conf', ''),
                'files': sorted(parsed.get('files', {}).keys()),
                'sha256': digest,
            })
            self.send_response(200)
            self.send_header('ETag', next_etag)
            self.end_headers()
            return
        if prefix == 'conf-local':
            parsed = json.loads(body.decode())
            assert parsed.get('main_conf') == 'conf/server.conf', parsed
            assert 'conf/local-only.conf' not in parsed.get('files', {}), parsed
            assert self.headers['If-Match'] == etags[self.path]
            receipts['conf_local']['puts'] += 1
            etags[self.path] = f'"server-seed-{receipts["conf_local"]["puts"] + 1}"'
            objects[self.path] = body
            self.send_response(200)
            self.send_header('ETag', etags[self.path])
            self.end_headers()
            return
        if self.path in objects:
            assert self.headers['If-Match'] == '"fixture"'
            receipts[prefix]['update_puts'] += 1
        else:
            assert self.headers['If-None-Match'] == '*'
            receipts[prefix] = {'before': digest, 'update_puts': 0}
        receipts[prefix].update(after=digest, marker_received=('pending-' + prefix + '-fixture').encode() in body)
        objects[self.path] = body
        self.send_response(200)
        self.end_headers()

    def log_message(self, *args):
        pass


with tempfile.TemporaryDirectory() as tmp, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Endpoint) as server:
    cert, key = Path(tmp) / 'fixture.pem', Path(tmp) / 'fixture.key'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=S3 loopback fixture', '-addext', 'subjectAltName=IP:127.0.0.1', '-keyout', key, '-out', cert], check=True, capture_output=True)
    subprocess.run([*ctl, 'keychain', sim, 'add-root-cert', cert], check=True)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    server.socket = tls.wrap_socket(server.socket, server_side=True)
    server.authenticated = []
    threading.Thread(target=server.serve_forever, daemon=True).start()
    for name in ['groups.sakamoto', 'mixed.sakamoto']:
        shutil.copyfile(fixtures / name, docs / name)
    cases = ['cancel', 'switch', 'edit', 'control']
    markers = [f's3-{step}-{case}' for step in ['waiting', 'release'] for case in cases]
    conf_markers = [f's3-conf-mutate-{idx}' for idx in [1, 2, 3, 4]]
    for marker in ['s3-after-rejection', 's3-restart', *markers, *conf_markers]:
        (docs / marker).unlink(missing_ok=True)
    (docs / 's3-endpoint').write_text(f'https://127.0.0.1:{server.server_port}')
    try:
        subprocess.run(['xcodebuild', '-project', 'ios/SakamotoNativeTests.xcodeproj', '-scheme', 'SakamotoNativeTests', '-destination', 'platform=iOS Simulator,id=' + sim, '-derivedDataPath', 'ios/build/mobile-recovery', '-parallel-testing-enabled', 'NO', '-resultBundlePath', str(fixtures / ('s3-' + str(time.time_ns()) + '.xcresult')), '-only-testing:SakamotoNativeTests/NativeProfileIsolationTests/testS3SettingsLifecycle', '-test-iterations', '2', '-test-repetition-relaunch-enabled', 'YES', 'test-without-building'], check=True)
        for prefix in cases:
            row = receipts[prefix]
            assert row['update_puts'] == int(prefix == 'control') and row['marker_received'] == (prefix == 'control') and (row['before'] == row['after']) == (prefix != 'control'), row
        assert receipts['same_session_signed_get'] and receipts['cold_start_signed_get']
        subprocess.run(['xcodebuild', '-project', 'ios/SakamotoNativeTests.xcodeproj', '-scheme', 'SakamotoNativeTests', '-destination', 'platform=iOS Simulator,id=' + sim, '-derivedDataPath', 'ios/build/mobile-recovery', '-parallel-testing-enabled', 'NO', '-resultBundlePath', str(fixtures / ('s3-conf-' + str(time.time_ns()) + '.xcresult')), '-only-testing:SakamotoNativeTests/NativeProfileIsolationTests/testS3ConfConflictAndResolutionEndToEnd', 'test-without-building'], check=True)
        assert len(receipts['conf_e2e']['puts']) == 4 and receipts['conf_e2e']['stale_etag_blocked'] and receipts['conf_e2e']['custom_merged_uploaded'], receipts['conf_e2e']
        assert receipts['conf_e2e']['puts'][1]['main_conf'] == 'conf/imported.conf'
        assert receipts['conf_local']['puts'] == 1, receipts['conf_local']
        (fixtures / 'ios-s3-settings.json').write_text(json.dumps(receipts, indent=2) + '\n')
    finally:
        (documents() / 's3-endpoint').unlink(missing_ok=True)
        server.shutdown()
