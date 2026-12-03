"""SigV4 authentication for loopback mobile sync tests with synthetic keys."""
import hashlib
import hmac
import http.server


class SignedFixtureEndpoint(http.server.BaseHTTPRequestHandler):
    def authentic(self, body):
        # Verify SigV4 over the actual request. The fixture uses a path without query or escapes.
        auth = self.headers.get('Authorization', '')
        try:
            algorithm, fields = auth.split(' ', 1)
            values = dict(field.split('=', 1) for field in fields.split(', '))
            access, scope = values['Credential'].split('/', 1)
            names = values['SignedHeaders']
            headers = ''.join(f'{key}:{self.headers[key].strip()}\n' for key in names.split(';'))
            digest = hashlib.sha256(body).hexdigest()
            canonical = '\n'.join([self.command, self.path, '', headers, names, digest])
            message = '\n'.join([algorithm, self.headers['X-Amz-Date'], scope, hashlib.sha256(canonical.encode()).hexdigest()])
            key = b'AWS4fixture'
            for part in scope.split('/'):
                key = hmac.digest(key, part.encode(), 'sha256')
            valid = algorithm == 'AWS4-HMAC-SHA256' and access == 'fixture' and hmac.compare_digest(hmac.new(key, message.encode(), 'sha256').hexdigest(), values['Signature'])
        except (KeyError, ValueError, AttributeError):
            valid = False
        if valid:
            self.server.authenticated.append((self.command, self.path))
        else:
            self.send_error(403)
        return valid
