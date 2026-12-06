#!/usr/bin/env python3
"""Serve only fixed files from a read-only plugin feed directory."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
from threading import BoundedSemaphore
from urllib.parse import unquote, urlsplit

ROOT = Path('/feed').resolve()
MAX_FILE_BYTES = 512 * 1024 * 1024
MAX_CONCURRENT_REQUESTS = 12


class FeedHandler(BaseHTTPRequestHandler):
    # Avoid disclosing a custom product/version banner to remote clients.
    server_version = 'StaticFeed'
    sys_version = ''
    protocol_version = 'HTTP/1.1'
    timeout = 5

    def setup(self):
        self.request.settimeout(self.timeout)
        super().setup()

    def do_GET(self):
        self.send_file()

    def do_HEAD(self):
        self.send_file(head_only=True)

    def do_POST(self):
        self.send_error(405)

    def do_PUT(self):
        self.send_error(405)

    def do_DELETE(self):
        self.send_error(405)

    def do_PATCH(self):
        self.send_error(405)

    def do_OPTIONS(self):
        self.send_error(405)

    def do_TRACE(self):
        self.send_error(405)

    def send_file(self, head_only=False):
        request_path = unquote(urlsplit(self.path).path)
        response_status = 200
        range_start = 0
        range_end = None
        if request_path == '/health':
            body = b'ok\n'
            content_type = 'text/plain; charset=utf-8'
            content_length = len(body)
            source = None
        else:
            relative = request_path.lstrip('/')
            if relative != 'manifest.json' and not re.fullmatch(r'plugins-(?:[1-9][0-9]*|[a-f0-9]{64})\.zip', relative):
                self.send_error(404)
                return
            target = (ROOT / relative).resolve()
            if ROOT not in target.parents or not target.is_file():
                self.send_error(404)
                return
            if target.stat().st_size > MAX_FILE_BYTES:
                self.send_error(413)
                return
            content_type = 'application/json' if target.suffix == '.json' else 'application/zip'
            body = None
            source = target
            file_size = target.stat().st_size
            content_length = file_size
            range_header = self.headers.get('Range')
            if range_header is not None:
                match = re.fullmatch(r'bytes=(\d*)-(\d*)', range_header.strip())
                if match is None or file_size == 0 or (not match.group(1) and not match.group(2)):
                    self.send_range_not_satisfiable(file_size)
                    return
                first, last = match.groups()
                if first:
                    range_start = int(first)
                    range_end = int(last) if last else file_size - 1
                    if range_start >= file_size or range_end < range_start:
                        self.send_range_not_satisfiable(file_size)
                        return
                    range_end = min(range_end, file_size - 1)
                else:
                    suffix_length = int(last)
                    if suffix_length <= 0:
                        self.send_range_not_satisfiable(file_size)
                        return
                    range_start = max(0, file_size - suffix_length)
                    range_end = file_size - 1
                response_status = 206
                content_length = range_end - range_start + 1
        self.send_response(response_status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(content_length))
        self.send_header('Cache-Control', 'no-cache')
        self.send_header('X-Content-Type-Options', 'nosniff')
        if source is not None:
            self.send_header('Accept-Ranges', 'bytes')
            if response_status == 206:
                self.send_header('Content-Range', f'bytes {range_start}-{range_end}/{file_size}')
        self.end_headers()
        if not head_only:
            if source is None:
                self.wfile.write(body)
            else:
                with source.open('rb') as stream:
                    stream.seek(range_start)
                    remaining = content_length
                    while remaining:
                        chunk = stream.read(min(1024 * 1024, remaining))
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        remaining -= len(chunk)

    def send_range_not_satisfiable(self, file_size):
        self.send_response(416)
        self.send_header('Content-Range', f'bytes */{file_size}')
        self.send_header('Content-Length', '0')
        self.send_header('Cache-Control', 'no-cache')
        self.end_headers()

    def log_message(self, format_string, *args):
        pass


class BoundedThreadingHTTPServer(ThreadingHTTPServer):
    request_queue_size = 16
    daemon_threads = True

    def __init__(self, server_address, request_handler_class):
        self._request_slots = BoundedSemaphore(MAX_CONCURRENT_REQUESTS)
        super().__init__(server_address, request_handler_class)

    def process_request(self, request, client_address):
        if not self._request_slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._request_slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._request_slots.release()


if __name__ == '__main__':
    BoundedThreadingHTTPServer(('0.0.0.0', 8088), FeedHandler).serve_forever()
