import json
import sqlite3
import os
import time
import subprocess
import hashlib
import ipaddress
import socket
from http.server import HTTPServer, BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
from database import get_db, init_db

PORT = 33363
DB_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'stories.db')

def get_db_stats():
    total_stories = 0
    db_size_mb = 0.0
    if os.path.exists(DB_PATH):
        try:
            conn = get_db()
            cursor = conn.cursor()
            cursor.execute('SELECT COUNT(*) as total FROM stories')
            row = cursor.fetchone()
            if row:
                total_stories = row['total']
            conn.close()
        except Exception:
            pass

        total_bytes = os.path.getsize(DB_PATH)
        for extra in ('-wal', '-shm'):
            extra_p = DB_PATH + extra
            if os.path.exists(extra_p):
                total_bytes += os.path.getsize(extra_p)
        db_size_mb = round(total_bytes / (1024 * 1024), 1)
    return total_stories, db_size_mb

# Tailscale uses 100.64.0.0/10. Python's is_private does not include it.
TAILSCALE_NET = ipaddress.ip_network("100.64.0.0/10")

def is_lan_ip(ip_str):
    try:
        ip = ipaddress.ip_address(ip_str)
        if ip.version == 6 and ip.ipv4_mapped is not None:
            ip = ip.ipv4_mapped
        if ip.is_loopback or ip.is_private:
            return True
        return ip.version == 4 and ip in TAILSCALE_NET
    except Exception:
        return False

# Caddy on the reverse proxy is the only peer allowed to supply X-Forwarded-For.
# It replaces that header with the real client, so the last hop is the visitor.
REVERSE_PROXY_IPS = {'192.168.50.101'}
TRUSTED_PROXIES = REVERSE_PROXY_IPS | {'127.0.0.1', '::1'}

def _known_names():
    names = {'localhost', socket.gethostname().lower(), socket.getfqdn().lower()}
    extra = os.environ.get('STORYCARDS_HOSTS', '')
    names.update(name.strip().lower() for name in extra.split(',') if name.strip())
    return names

KNOWN_NAMES = _known_names()

def _normalise_ip(ip_str):
    if ip_str.startswith('::ffff:'):
        return ip_str[7:]
    return ip_str

def get_client_ip(handler):
    peer = _normalise_ip(handler.client_address[0])
    xff = handler.headers.get('X-Forwarded-For', '')
    if peer in TRUSTED_PROXIES and xff:
        parts = [p.strip() for p in xff.split(',') if p.strip()]
        if parts:
            return _normalise_ip(parts[-1])
    return peer

def client_is_local(handler):
    return is_lan_ip(get_client_ip(handler))

def _host_allowed(handler):
    """Refuse unknown direct Host names so DNS rebinding cannot reach port 33363.

    Requests arriving from the dedicated Caddy reverse proxy already had their
    public Host matched against the Caddyfile site block.
    """
    host_header = (handler.headers.get('Host') or '').strip()
    if not host_header:
        return False
    peer = _normalise_ip(handler.client_address[0])
    if peer in REVERSE_PROXY_IPS and handler.headers.get('X-Forwarded-For'):
        return True
    host = urlparse(f'//{host_header}').hostname or ''
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        pass
    return host.rstrip('.').lower() in KNOWN_NAMES

def _same_origin_post(handler):
    """Require same-origin headers so another website cannot fire drive-by POSTs."""
    if not _host_allowed(handler):
        return False
    origin = handler.headers.get('Origin')
    if not origin:
        return True
    host_header = (handler.headers.get('Host') or '').strip().lower()
    return bool(host_header) and urlparse(origin).netloc.lower() == host_header

# Rate limiting state
ratelimits = {}

# Common archiver and screenshot bot user-agents
BOT_KEYWORDS = [
    'bot', 'spider', 'crawl', 'archiver', 'archive', 'screenshot', 'slurp', 
    'headless', 'chrome-lighthouse', 'wget', 'curl', 'python-requests',
    'ia_archiver', 'googlebot', 'bingbot', 'twitterbot', 'facebot',
    'discordbot', 'whatsapp', 'telegrambot'
]

def is_bot(ua):
    if not ua: return True
    ua = ua.lower()
    return any(k in ua for k in BOT_KEYWORDS)

# Global & per-IP rate limiting state
ratelimits = {}
global_history = {'story': [], 'comment': []}

def check_ratelimit(ip, action):
    now = time.time()
    
    # Global limit (Total server load protection)
    global_limit = 1 if action == 'story' else 10
    global_history[action] = [t for t in global_history[action] if now - t < 60]
    if len(global_history[action]) >= global_limit:
        return False

    # Per-IP limit
    if ip not in ratelimits:
        ratelimits[ip] = {'story': [], 'comment': []}
    ratelimits[ip][action] = [t for t in ratelimits[ip][action] if now - t < 60]
    limit = 1 if action == 'story' else 5
    if len(ratelimits[ip][action]) >= limit:
        return False
    
    ratelimits[ip][action].append(now)
    global_history[action].append(now)
    return True

# Helper for Point 2 (Mad Libs)
def apply_mad_libs(text):
    from review_worker import mad_libs_filter
    return mad_libs_filter(text)

# Helper for Point 3 (Moderation)
def moderate_sync(content, is_comment=False):
    from review_worker import moderate_content
    return moderate_content(content, is_comment)

class StoryHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        if url.path == '/':
            self.send_response(200)
            self.send_header('Content-type', 'text/html')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            with open('index.html', 'rb') as f:
                self.wfile.write(f.read())
        elif url.path == '/robots.txt':
            self.send_response(200)
            self.send_header('Content-type', 'text/plain')
            self.end_headers()
            self.wfile.write(b"User-agent: *\nDisallow: /\n")
        elif url.path == '/api/stories':
            ua = self.headers.get('User-Agent', '')
            user_is_bot = is_bot(ua)
            query_params = parse_qs(url.query)
            date_filter = query_params.get('date', [None])[0]
            limit_val = query_params.get('limit', [None])[0]
            offset_val = query_params.get('offset', [None])[0]
            sort_val = query_params.get('sort', ['latest'])[0]
            ids_val = query_params.get('ids', [None])[0]

            conn = get_db()
            cursor = conn.cursor()
            
            # If bot, ONLY show approved content. If human, show all (frontend filters)
            conditions = []
            params = []
            if user_is_bot:
                conditions.append('moderated = 1')
            if date_filter:
                conditions.append('strftime("%Y-%m-%d", created_at, "localtime") = ?')
                params.append(date_filter)
            if ids_val:
                try:
                    parsed_ids = [int(x.strip()) for x in ids_val.split(',') if x.strip().isdigit()]
                    if parsed_ids:
                        placeholders = ','.join(['?'] * len(parsed_ids))
                        conditions.append(f'id IN ({placeholders})')
                        params.extend(parsed_ids)
                    else:
                        conditions.append('1 = 0')
                except Exception:
                    pass

            where_clause = f"WHERE {' AND '.join(conditions)}" if conditions else ""
            
            # Total count for pagination metadata
            cursor.execute(f'SELECT COUNT(*) as total FROM stories {where_clause}', params)
            total_row = cursor.fetchone()
            total_count = total_row['total'] if total_row else 0

            # Sorting order
            if sort_val == 'top':
                order_clause = 'ORDER BY COALESCE(upvotes, 0) DESC, id DESC'
            else:
                order_clause = 'ORDER BY created_at DESC, id DESC'

            # Pagination parameters
            pagination_clause = ''
            exec_params = list(params)
            if limit_val is not None:
                try:
                    limit_int = max(1, min(100, int(limit_val)))
                    pagination_clause = 'LIMIT ?'
                    exec_params.append(limit_int)
                    if offset_val is not None:
                        offset_int = max(0, int(offset_val))
                        pagination_clause += ' OFFSET ?'
                        exec_params.append(offset_int)
                except (ValueError, TypeError):
                    pass

            cursor.execute(f'SELECT * FROM stories {where_clause} {order_clause} {pagination_clause}', exec_params)
            
            stories = [dict(row) for row in cursor.fetchall()]
            local_viewer = client_is_local(self)
            # Add all comments for each story (oldest first, so new comments appear at the bottom)
            for story in stories:
                story['can_delete'] = local_viewer
                if user_is_bot:
                    cursor.execute('SELECT id, nickname, comment, review, moderated, created_at FROM comments WHERE story_id = ? AND moderated = 1 ORDER BY created_at ASC, id ASC', (story['id'],))
                else:
                    cursor.execute('SELECT id, nickname, comment, review, moderated, created_at FROM comments WHERE story_id = ? ORDER BY created_at ASC, id ASC', (story['id'],))
                story['comments'] = [dict(row) for row in cursor.fetchall()]
            conn.close()
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.send_header('X-Total-Count', str(total_count))
            self.send_header('Access-Control-Expose-Headers', 'X-Total-Count')
            self.end_headers()
            self.wfile.write(json.dumps(stories).encode())

        elif url.path == '/api/calendar-dates':
            ua = self.headers.get('User-Agent', '')
            user_is_bot = is_bot(ua)
            conn = get_db()
            cursor = conn.cursor()
            where = "WHERE moderated = 1" if user_is_bot else ""
            cursor.execute(f'SELECT strftime("%Y-%m-%d", created_at, "localtime") as date, COUNT(*) as count FROM stories {where} GROUP BY date')
            rows = cursor.fetchall()
            conn.close()
            data = {r['date']: r['count'] for r in rows if r['date']}

            total_stories, db_size_mb = get_db_stats()

            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.send_header('X-Total-Stories', str(total_stories))
            self.send_header('X-Db-Size-Mb', f"{db_size_mb:.1f}")
            self.send_header('Access-Control-Expose-Headers', 'X-Total-Stories, X-Db-Size-Mb')
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())

        elif url.path == '/api/stats':
            total_stories, db_size_mb = get_db_stats()
            data = {
                'total_stories': total_stories,
                'db_size_mb': db_size_mb
            }
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(data).encode())
        elif url.path == '/api/latest-podcast':
            pod_dir = '/home/k/web-apps/story-cards/podcasts'
            # Support both mp3 and m4a
            files = [f for f in os.listdir(pod_dir) if f.endswith('.mp3') or f.endswith('.m4a')]
            if not files:
                self.send_response(404); self.end_headers(); return
            # Get newest file by modification time
            latest = max([os.path.join(pod_dir, f) for f in files], key=os.path.getmtime)
            filename = os.path.basename(latest)
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'url': f'/podcasts/{filename}', 'filename': filename}).encode())

        elif url.path == '/api/export-script':
            conn = get_db(); cursor = conn.cursor()
            cursor.execute('SELECT nickname, content, review FROM stories WHERE moderated = 1 ORDER BY created_at DESC LIMIT 20')
            rows = cursor.fetchall()
            conn.close()
            
            script = "STORYCARDS COMMUNITY DIGEST\n========================\n\n"
            for r in rows:
                script += f"STORY BY @{r['nickname']}:\n{r['content']}\n\nMODERATOR'S TAKE:\n{r['review']}\n"
                script += "-"*30 + "\n\n"
            
            self.send_response(200)
            self.send_header('Content-type', 'text/plain')
            self.end_headers()
            self.wfile.write(script.encode())

        elif url.path == '/api/bookmarks':
            client_ip = get_client_ip(self)
            query_params = parse_qs(url.query)
            nickname = query_params.get('nickname', [None])[0]
            
            keys = []
            if nickname and nickname.strip():
                keys.append(f"user_{nickname.strip().lower()}")
            if is_lan_ip(client_ip):
                keys.append(f"lan_{client_ip}")
                keys.append("lan_shared")
            
            saved_ids = []
            if keys:
                conn = get_db(); cursor = conn.cursor()
                placeholders = ','.join(['?'] * len(keys))
                cursor.execute(f'SELECT DISTINCT story_id FROM user_bookmarks WHERE user_key IN ({placeholders}) ORDER BY created_at DESC', keys)
                saved_ids = [row['story_id'] for row in cursor.fetchall()]
                conn.close()
            
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'saved_ids': saved_ids}).encode())

        elif url.path.startswith('/podcasts/'):
            from urllib.parse import unquote
            filename = os.path.basename(unquote(url.path))
            filepath = os.path.join('/home/k/web-apps/story-cards/podcasts', filename)
            if os.path.exists(filepath):
                self.send_response(200)
                # Set correct mime type based on extension
                mime = 'audio/mp4' if filename.endswith('.m4a') else 'audio/mpeg'
                self.send_header('Content-type', mime)
                self.end_headers()
                with open(filepath, 'rb') as f:
                    self.wfile.write(f.read())
            else:
                self.send_error(404)
        else:
            self.send_error(404)

    def do_POST(self):
        url = urlparse(self.path)
        ctype = (self.headers.get('Content-Type') or '').split(';', 1)[0].strip().lower()
        if ctype != 'application/json':
            self.send_response(415)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'error': 'expected application/json'}).encode())
            return
        if not _same_origin_post(self):
            self.send_response(403)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'error': 'cross-origin request refused'}).encode())
            return
        try:
            content_length = int(self.headers.get('Content-Length') or 0)
            if content_length <= 0 or content_length > 100_000:
                raise ValueError('invalid length')
            post_data = self.rfile.read(content_length).decode('utf-8')
            data = json.loads(post_data)
            if not isinstance(data, dict):
                raise ValueError('expected object')
        except (TypeError, ValueError, UnicodeDecodeError, json.JSONDecodeError):
            self.send_response(400)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'error': 'invalid json body'}).encode())
            return
        client_ip = get_client_ip(self)
        
        if url.path == '/api/submit':
            if not check_ratelimit(client_ip, 'story'):
                self.send_response(429); self.end_headers(); return
            
            nickname = data.get('nickname', 'Anonymous')[:25]
            content = data.get('content', '')[:5000]
            if content:
                conn = get_db(); cursor = conn.cursor()
                cursor.execute('INSERT INTO stories (nickname, content) VALUES (?, ?)', (nickname, content))
                conn.commit(); conn.close()
                self.send_response(201); self.end_headers()
        
        elif url.path == '/api/comment':
            if not check_ratelimit(client_ip, 'comment'):
                self.send_response(429); self.end_headers(); return
            
            story_id = data.get('story_id')
            nickname = data.get('nickname', 'Anonymous')[:25]
            comment = data.get('comment', '')[:200]
            if story_id and comment:
                conn = get_db(); cursor = conn.cursor()
                cursor.execute('INSERT INTO comments (story_id, nickname, comment) VALUES (?, ?, ?)', (story_id, nickname, comment))
                conn.commit(); conn.close()
                self.send_response(201); self.end_headers()

        elif url.path == '/api/upvote':
            story_id = data.get('id')
            delta = data.get('delta', 1)
            if not story_id or delta not in (1, -1):
                self.send_response(400); self.end_headers(); return
            
            ua = self.headers.get('User-Agent', '')
            voter_key = hashlib.sha256(f"{client_ip}:{ua}".encode()).hexdigest()[:32]
            
            conn = get_db(); cursor = conn.cursor()
            cursor.execute('SELECT 1 FROM story_upvotes WHERE story_id = ? AND voter_key = ?', (story_id, voter_key))
            has_voted = cursor.fetchone() is not None
            
            if delta == 1:
                if not has_voted:
                    cursor.execute('INSERT OR IGNORE INTO story_upvotes (story_id, voter_key) VALUES (?, ?)', (story_id, voter_key))
                    cursor.execute('UPDATE stories SET upvotes = COALESCE(upvotes, 0) + 1 WHERE id = ?', (story_id,))
                    conn.commit()
            elif delta == -1:
                # Security: Only allow removing an upvote if THIS voter originally cast it!
                if has_voted:
                    cursor.execute('DELETE FROM story_upvotes WHERE story_id = ? AND voter_key = ?', (story_id, voter_key))
                    cursor.execute('UPDATE stories SET upvotes = MAX(0, COALESCE(upvotes, 0) - 1) WHERE id = ?', (story_id,))
                    conn.commit()
            
            cursor.execute('SELECT upvotes FROM stories WHERE id = ?', (story_id,))
            row = cursor.fetchone()
            conn.close()
            new_count = row['upvotes'] if row and row['upvotes'] is not None else 0
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'id': story_id, 'upvotes': new_count}).encode())

        elif url.path == '/api/bookmarks':
            story_id = data.get('story_id')
            action = data.get('action', 'add')
            nickname = data.get('nickname')
            
            if not story_id or action not in ('add', 'remove'):
                self.send_response(400); self.end_headers(); return
            
            keys = []
            if nickname and nickname.strip():
                keys.append(f"user_{nickname.strip().lower()}")
            if is_lan_ip(client_ip):
                keys.append(f"lan_{client_ip}")
                keys.append("lan_shared")
            
            if keys:
                conn = get_db(); cursor = conn.cursor()
                if action == 'add':
                    for k in keys:
                        cursor.execute('INSERT OR IGNORE INTO user_bookmarks (user_key, story_id) VALUES (?, ?)', (k, story_id))
                else:
                    placeholders = ','.join(['?'] * len(keys))
                    cursor.execute(f'DELETE FROM user_bookmarks WHERE story_id = ? AND user_key IN ({placeholders})', [story_id] + keys)
                conn.commit(); conn.close()
            
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'ok': True}).encode())

        elif url.path == '/api/delete':
            if not client_is_local(self):
                self.send_response(403)
                self.send_header('Content-type', 'application/json')
                self.end_headers()
                self.wfile.write(json.dumps({'error': 'local only'}).encode())
                return

            item_type = data.get('type')
            try:
                item_id = int(data.get('id'))
            except (TypeError, ValueError):
                self.send_response(400); self.end_headers(); return
            if item_type not in ('story', 'comment') or item_id < 1:
                self.send_response(400); self.end_headers(); return

            conn = get_db(); cursor = conn.cursor()
            if item_type == 'comment':
                cursor.execute('SELECT 1 FROM comments WHERE id = ?', (item_id,))
                if cursor.fetchone() is None:
                    conn.close()
                    self.send_response(404); self.end_headers(); return
                cursor.execute('DELETE FROM comments WHERE id = ?', (item_id,))
            else:
                cursor.execute('SELECT 1 FROM stories WHERE id = ?', (item_id,))
                if cursor.fetchone() is None:
                    conn.close()
                    self.send_response(404); self.end_headers(); return
                cursor.execute('DELETE FROM comments WHERE story_id = ?', (item_id,))
                cursor.execute('DELETE FROM story_upvotes WHERE story_id = ?', (item_id,))
                cursor.execute('DELETE FROM user_bookmarks WHERE story_id = ?', (item_id,))
                cursor.execute('DELETE FROM stories WHERE id = ?', (item_id,))
            conn.commit(); conn.close()
            self.send_response(200)
            self.send_header('Content-type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({'ok': True, 'type': item_type, 'id': item_id}).encode())

        elif url.path == '/api/rehabilitate':
            # Point 3: User edits their rejected content
            item_id = data.get('id')
            item_type = data.get('type') # 'story' or 'comment'
            new_text = data.get('content')
            nickname = data.get('nickname')

            conn = get_db(); cursor = conn.cursor()
            
            # 1. Moderation check
            status = moderate_sync(new_text, is_comment=(item_type == 'comment'))
            
            # 2. If STILL rejected, apply Mad Libs (Point 2)
            final_text = new_text
            if status is None:
                # No model could moderate it right now: store as pending for the worker to retry.
                status = 0
            elif status == -1:
                final_text = apply_mad_libs(new_text)
                status = 1 # Force approve after filtering
            
            if item_type == 'story':
                cursor.execute('UPDATE stories SET content = ?, moderated = ?, review = NULL WHERE id = ? AND nickname = ?', (final_text, status, item_id, nickname))
            else:
                cursor.execute('UPDATE comments SET comment = ?, moderated = ?, review = NULL WHERE id = ? AND nickname = ?', (final_text, status, item_id, nickname))
            
            conn.commit(); conn.close()
            self.send_response(200); self.end_headers()

if __name__ == '__main__':
    os.chdir(os.path.dirname(os.path.abspath(__file__)))
    init_db()
    # Use ThreadingHTTPServer to handle multiple requests without hanging
    server = ThreadingHTTPServer(('0.0.0.0', PORT), StoryHandler)
    print(f'Multi-threaded Server running at http://localhost:{PORT}')
    server.serve_forever()
