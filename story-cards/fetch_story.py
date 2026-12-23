#!/usr/bin/env python3
"""
StoryCards Story Fetcher & Generator
Fetches real narrative stories from Lemmy and Hacker News, or generates them via NVIDIA LLM.
Reddit public RSS is paused (the feeds started returning "Not Found" on 2026-11-17).
Features:
- Balanced 3-way split: 1/3 Finance (YOLO, loss porn, degenerate trades),
  1/3 Tech/IT/Engineering (work fails, production blunders, getting fired),
  and 1/3 Life Stories (TIFU, confessions, funny personal mishaps).
- Robust filtering to eliminate boring advice questions, ETF debates, retirement accounts,
  corporate due diligence, and tech support configuration questions.
- High-quality AI fallback adhering to the exact same 3-way split ratio.
"""

import os
import llm_client
import re
import json
import html
import time
import random
import sqlite3
import sys
import urllib.parse
import urllib.request
import urllib.error
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone
from difflib import SequenceMatcher

# ── Paths & Config ─────────────────────────────────────────────
BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DB_PATH = os.path.join(BASE_DIR, 'stories.db')
ENV_PATH = os.path.join(BASE_DIR, '.env')

# Load .env if present
if os.path.exists(ENV_PATH):
    with open(ENV_PATH, 'r') as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith('#') and '=' in line:
                k, v = line.split('=', 1)
                os.environ.setdefault(k.strip(), v.strip().strip("'\""))

NVIDIA_BASE_URL = os.environ.get('NVIDIA_BASE_URL', 'https://integrate.api.nvidia.com/v1')
NVIDIA_API_KEY = os.environ.get('NVIDIA_API_KEY', '')
NVIDIA_MODEL = os.environ.get('NVIDIA_MODEL', 'nvidia/nemotron-3-ultra-550b-a55b')

# Financial & market loss subreddits (strictly YOLO / options / crypto / degenerate chaos)
FINANCIAL_SUBREDDITS = ['wallstreetbets', 'pennystocks', 'CryptoCurrency', 'options', 'SatoshiStreetBets']

# Tech, IT, and Engineering disaster subreddits (funny work fails, sysadmin screw-ups, getting fired)
TECH_SUBREDDITS = ['talesfromtechsupport', 'sysadmin', 'cscareerquestions']

# General narrative subreddits (real life confessions, mishaps, entertaining drama)
GENERAL_SUBREDDITS = ['tifu', 'confession', 'CasualConversation', 'AmItheAsshole', 'offmychest']

USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36 StoryCardsHomelab/1.0'

# Public subreddit RSS now answers with an Atom document titled "Not Found".
# The old fetcher stays in this file. Set this to False to call it again.
REDDIT_PAUSED = True

SOURCE_USER_AGENT = 'StoryCardsFetcher/1.0 (personal homelab reader)'
LEMMY_INSTANCE = 'https://lemmy.world'
# Lemmy communities across lemmy.world and federated instances.
LEMMY_COMMUNITIES = [
    ('goodoffmychest', 'lifestory'),
    ('offmychest', 'lifestory'),
    ('confessions', 'lifestory'),
    ('aitah', 'lifestory'),
    ('tifu', 'lifestory'),
    ('casualconversation', 'lifestory'),
    ('casualconversation@piefed.social', 'lifestory'),
    ('casualconversation@lemm.ee', 'lifestory'),
    ('sysadmin', 'tech'),
    ('sysadmin@lemmy.ml', 'tech'),
    ('talesfromtechsupport', 'tech'),
    ('selfhosted', 'tech'),
    ('programming@programming.dev', 'tech'),
    ('wallstreetbets', 'finance'),
    ('wallstreetbets@lemmy.ml', 'finance'),
    ('crypto@lemmy.ml', 'finance'),
    ('cryptocurrency@lemmy.ml', 'finance'),
    ('personalfinance@lemmy.ml', 'finance'),
    ('investing', 'finance'),
    ('stocks', 'finance'),
]
HN_API = 'https://hacker-news.firebaseio.com/v0'
HN_ASK_LOOKAHEAD = 30

# Keywords indicating financial disaster, trading losses, or bad investment regrets
FINANCIAL_LOSS_KEYWORDS = [
    'loss', 'lost', 'saving', '0dte', 'yolo', 'margin', 'liquidat',
    'dip', 'option', 'call', 'put', 'gamble', 'broke', 'debt',
    'invest', 'penny stock', 'crypto', 'bitcoin', 'portfolio', 'down 9',
    'down 8', 'down 7', 'down 6', 'down 5', 'blew', 'all-in', 'rugpull',
    'rug pull', 'bankrupt', 'ruined', 'guh', 'wendy', 'retard', 'stupid',
    'regret', 'crash', 'tank', 'scam', 'short', 'leverag', 'wipeout',
    'wiped out', 'fucked up', 'rekt', 'bleeding'
]

# Keywords indicating tech, IT, engineering, and workplace screwups
TECH_FAIL_KEYWORDS = [
    'fired', 'job', 'boss', 'database', 'production', 'prod', 'server',
    'deploy', 'backup', 'rm -rf', 'drop table', 'outage', 'downtime',
    'aws', 'cloud', 'script', 'it ticket', 'sysadmin', 'root', 'ssh',
    'pipeline', 'git', 'pushed', 'credential', 'api key', 'secret',
    'crash', 'glitch', 'firewall', 'cable', 'dns', 'bgp', 'reply all',
    'email blast', 'intern', 'first day', 'hr', 'terminated', 'resigned',
    'disciplinary', 'incident', 'postmortem', 'fuckup', 'blunder',
    'disaster', 'catastrophe', 'unplugged', 'datacenter', 'data center',
    'escalat', 'pagerduty', 'on-call', 'broken', 'hotfix', 'staging',
    'tab completion', 'shredded'
]

# Patterns that indicate boring financial planning, retirement advice, ETF comparisons, and corporate DD
BORING_FINANCIAL_PATTERNS = [
    r'\b(ucits|etf|etfs|index fund|index funds|bogle|boglehead|roth ira|traditional ira|401k|403b|hsa|isa|sipp|tax drag|tax loss harvesting|expense ratio|dividend yield|dollar[- ]cost averag|dca|emergency fund|hysa|high[- ]yield savings|treasury bills?|t[- ]bills?|government bonds?|asset allocation|compound interest|financial planner|fiduciary|safe withdrawal rate|fire movement|vanguard|fidelity|schwab index)\b',
    r'\b(due diligence|bull thesis|bear thesis|operating income|ebitda|balance sheet|quarterly earnings|p/e ratio|valuation multiple|market cap analysis|financial statement|revenue growth|price target|analyst rating)\b'
]

# Patterns that indicate boring tech configuration questions, vendor comparisons, or interview prep
BORING_TECH_PATTERNS = [
    r'\b(which is the best|what should i use|any recommendations? for|help me choose|how do you configure|best practice for|looking for advice|how to setup|how do i setup|how do i configure|what ticketing system|vendor recommendations?|pricing for|licensing question|salary advice|resume review|prep for interview)\b'
]

# Patterns that indicate advice-seeking, questions, or generic discussion starters
ADVICE_QUESTION_PATTERNS = [
    r'^(which|what|where|how|why|should|is|can|could|would|will|any|does|do|has|have|are|rate my|advice on|need advice|thoughts on|seeking advice|recommendations? for|help with|question regarding)\b',
    r'\b(which is the best|what should i|should i buy|should i sell|how to invest|where to invest|how do i|is it worth it|can i afford|what do you think of|rate my portfolio|portfolio review|help me choose|need some advice|financial advice|any thoughts on|am i doing this right|any recommendations|looking for advice|best .* to buy)\b',
    r'^(what is your|what are your|tell me about|what was your|has anyone|anyone else|cmv:|change my view|unpopular opinion:?|discussion:?|question:?|poll:?)\b'
]

FUNNY_NICKNAMES = [
    "SarcasticPenguin", "CaptainUnderpants", "ExistentialCucumber",
    "AngryPotato", "DepressedUnicorn", "ProfessionalIdiot",
    "CaffeineAddict42", "CryingInTheClub", "LordOfTheSocks",
    "AnxiousAvocado", "SleepySloth", "ChaosMuffin",
    "CursedWithGoodLooks", "ProfessionalOverthinker",
    "TiredOfThisShit", "AccidentallyFamous", "CryingInTheShower",
    "EmotionalSupportGoblin", "CursedWithCharm", "ProfessionalMenace",
    "ConsoleCowboy", "BashCatastrophe", "ProductionSlayer"
]

FINANCIAL_FALLBACK_PROMPTS = [
    "Write a hilarious, self-deprecating first-person confession about losing a huge sum of money or life savings on a terribly thought-out stock options play or meme crypto investment.",
    "Write a funny and absurd first-person confession about trying to day trade while at work, getting margin called, and the resulting chaos.",
    "Write an entertaining first-person story about putting rent or tuition money into an obscure penny stock or crypto rugpull based on bad Reddit advice.",
    "Write a chaotic first-person story about accidentally placing a massive market order instead of a limit order on a volatile stock and immediately watching it tank.",
    "Write a hilarious first-person story about taking financial advice from a bizarre internet influencer or Discord group and losing everything on 0DTE options.",
    "Write a self-deprecating first-person story about hiding a catastrophic crypto liquidation from a spouse or partner while pretending everything is fine."
]

TECH_FALLBACK_PROMPTS = [
    "Write a hilarious, self-deprecating first-person confession about an IT sysadmin or junior software engineer who accidentally ran a destructive command (like dropping the production database or running rm -rf on the main server) on a Friday afternoon, causing total corporate chaos or nearly getting fired.",
    "Write an entertaining, relatable first-person confession about accidentally replying-all or sending a snarky internal Slack message complaining about executive leadership to the entire company.",
    "Write a funny, chaotic first-person story about pushing hardcoded production AWS credentials or API keys to a public GitHub repo or breaking the main payment gateway during peak shopping hours.",
    "Write an absurd first-person IT sysadmin confession about an automation script going completely rogue, accidentally wiping laptops, revoking company-wide access, or causing a massive office meltdown.",
    "Write a hilarious first-person tech support story about a disastrous hardware or network mistake—like unplugging the core corporate rack to plug in a vacuum cleaner or tripping a datacenter fire suppression system.",
    "Write a funny first-person confession from an engineer who bluffed their way through a deployment, took down the entire company infrastructure, and got escorted out of the building by HR."
]

LIFESTORY_FALLBACK_PROMPTS = [
    "Write an absurd, real-sounding first-person story about an embarrassing mix-up or misunderstanding in a public setting (like a gym, supermarket, or job interview).",
    "Write a relatable and funny first-person story about a catastrophic cooking, baking, or DIY home improvement fail that spiralled out of control.",
    "Write an entertaining first-person story about a petty neighbourhood feud or bizarre encounter with an eccentric stranger.",
    "Write a funny first-person confession about a grand, romantic or impressive gesture that failed completely and horribly in public.",
    "Write a hilarious first-person story about accidentally sending an unhinged text or email to the wrong person, like a boss or in-law."
]

def get_db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn

def normalise_title(text: str) -> str:
    """Strip emojis, markdown, punctuation, and extra whitespace for fuzzy matching."""
    if not text:
        return ""
    cleaned = re.sub(r'[^\w\s]', '', text.lower())
    return ' '.join(cleaned.split())

def is_story_duplicate(conn, title: str, full_content: str, author: str = None, source_timestamp: str = None) -> bool:
    """
    Robust multi-layer duplicate detection against existing database stories:
    0. Exact poster username + source timestamp match (instant indexed check across ALL stories).
    1. Poster username check: if this author has previously posted in the database, verify if any
       of their stories share title, opening sentences, or high similarity (all-time, no LIMIT).
    2. Global title prefix match across ALL database stories (all-time, no LIMIT).
    3. Normalised fuzzy title matching, substring containment, opening sentence match.
    4. Vocabulary Jaccard similarity and sequence similarity across expanded history (1000 stories).
    """
    if not full_content:
        return False

    cur = conn.cursor()

    # Layer 0: Exact poster username + source timestamp match across ALL stories
    if author and source_timestamp:
        cur.execute("PRAGMA table_info(stories)")
        cols = [r['name'] for r in cur.fetchall()]
        if 'source_timestamp' in cols:
            row = cur.execute(
                "SELECT id FROM stories WHERE (nickname = ? OR nickname = ?) AND source_timestamp = ? LIMIT 1",
                (author, author[:25], source_timestamp)
            ).fetchone()
            if row:
                return True

    # Layer 1: Same poster username history check (all-time, no LIMIT)
    if author and author not in FUNNY_NICKNAMES and author.lower() != 'anon':
        author_stories = cur.execute(
            "SELECT id, content FROM stories WHERE nickname = ? OR nickname = ? ORDER BY id DESC",
            (author, author[:25])
        ).fetchall()
        for sid, scontent in author_stories:
            if not scontent:
                continue
            lines = [l.strip() for l in scontent.split('\n') if l.strip()]
            ext_title = lines[0] if lines else ""
            if normalise_title(title) and normalise_title(title) == normalise_title(ext_title):
                return True
            if len(full_content) >= 50 and (full_content[:80].lower() in scontent.lower() or scontent[:80].lower() in full_content.lower()):
                return True
            cand_w = set(re.findall(r'\b[a-zA-Z]{4,}\b', full_content.lower()))
            ext_w = set(re.findall(r'\b[a-zA-Z]{4,}\b', scontent.lower()))
            if cand_w and ext_w:
                overlap = len(cand_w & ext_w) / max(len(cand_w | ext_w), 1)
                if overlap >= 0.40:
                    return True

    title_clean = title.strip() if title else ""
    first_line_clean = title_clean.split('\n')[0].strip()
    norm_candidate_title = normalise_title(first_line_clean)

    # Layer 2: Global title prefix match across entire database (all-time, no LIMIT)
    if norm_candidate_title and len(norm_candidate_title) >= 12:
        exact_match = cur.execute(
            "SELECT id FROM stories WHERE content LIKE ? LIMIT 1",
            (f"{first_line_clean}%",)
        ).fetchone()
        if exact_match:
            return True

    # Layer 3 to 5: Broader sequence and fuzzy matching across recent 1000 stories (expanded from 100)
    candidate_words = set(re.findall(r'\b[a-zA-Z]{4,}\b', full_content.lower()))
    existing_stories = cur.execute("SELECT id, content FROM stories ORDER BY id DESC LIMIT 1000").fetchall()

    for sid, scontent in existing_stories:
        if not scontent:
            continue

        lines = [l.strip() for l in scontent.split('\n') if l.strip()]
        existing_title = lines[0] if lines else ""
        norm_existing_title = normalise_title(existing_title)

        # Title match (exact or fuzzy)
        if norm_candidate_title and norm_existing_title:
            if norm_candidate_title == norm_existing_title:
                return True
            if SequenceMatcher(None, norm_candidate_title, norm_existing_title).ratio() >= 0.75:
                return True

        # Title substring containment (for meaningful titles >= 15 chars)
        if len(first_line_clean) >= 15 and first_line_clean.lower() in scontent.lower():
            return True
        if len(existing_title) >= 15 and existing_title.lower() in full_content.lower():
            return True

        # Opening text match
        if len(full_content) >= 60 and full_content[:60].lower() in scontent.lower():
            return True
        if len(scontent) >= 60 and scontent[:60].lower() in full_content.lower():
            return True

        # Word overlap (Jaccard similarity on 4+ letter words)
        existing_words = set(re.findall(r'\b[a-zA-Z]{4,}\b', scontent.lower()))
        if candidate_words and existing_words:
            overlap = len(candidate_words & existing_words) / max(len(candidate_words | existing_words), 1)
            if overlap >= 0.55:
                return True

        # Sequence similarity on the first 500 characters
        content_sim = SequenceMatcher(None, full_content[:500].lower(), scontent[:500].lower()).ratio()
        if content_sim >= 0.65:
            return True

    return False

def clean_reddit_text(raw_html):
    """Convert Reddit HTML content to clean, readable plain text."""
    if not raw_html:
        return ""
    
    match = re.search(r'<!-- SC_OFF --><div class="md">(.*?)</div><!-- SC_ON -->', raw_html, re.DOTALL)
    body_html = match.group(1) if match else raw_html

    text = html.unescape(body_html)
    text = re.sub(r'</p>\s*<p>', '\n\n', text)
    text = re.sub(r'<br\s*/?>', '\n', text)
    text = re.sub(r'<li[^>]*>', '• ', text)
    text = re.sub(r'</li>', '\n', text)
    text = re.sub(r'<[^>]+>', '', text)
    text = re.sub(r'https?://\S+', '', text)
    lines = [re.sub(r'[ \t]+', ' ', l).strip() for l in text.split('\n')]
    text = '\n'.join(l for l in lines if l)

    text = re.sub(r'(?i)I am a bot, and this action was performed automatically.*', '', text)
    text = re.sub(r'(?i)Please contact the moderators of this subreddit.*', '', text)
    return text.strip()

def is_candidate_story_valid(title: str, body: str, subreddit: str, category: str) -> tuple[bool, str]:
    """
    Screens candidate posts to filter out boring advice requests, ETF comparisons,
    corporate DD, tech help questions, and ensures personal narrative flavour.
    """
    title_clean = title.strip()
    full_text = f"{title_clean}\n\n{body.strip()}".strip()
    title_lower = title_clean.lower()

    # 1. Skip sticky, meta, megathread, mod announcements
    meta_keywords = [
        '[meta]', 'megathread', 'weekly', 'daily discussion', 'rules', 'reminder',
        'announcement', 'community update', 'moderator', 'welcome', 'discussion thread',
        'weekend discussion', 'what are your moves', 'earnings thread'
    ]
    if any(k in title_lower for k in meta_keywords):
        return False, "Meta/mod/megathread post"

    # 2. Skip obvious advice-seeking and discussion prompt patterns
    for pat in ADVICE_QUESTION_PATTERNS:
        if re.search(pat, title_clean, re.IGNORECASE):
            if not re.search(r'\b(tifu|aita|confession|lost|blew|fucked up|ruined|yolo|fired|nuked|dropped|blunder)\b', title_lower):
                return False, f"Advice-seeking or prompt pattern matched: {pat}"

    # 3. Category-specific screenings
    if category == "finance":
        for pat in BORING_FINANCIAL_PATTERNS:
            if re.search(pat, full_text, re.IGNORECASE):
                return False, f"Boring financial planning/DD pattern matched: {pat}"

        if title_clean.endswith('?') and not re.search(r'\b(lost|blew|ruined|yolo|margin|fucked|liquidat|down)\b', title_lower):
            return False, "Financial post title is a question without loss/disaster narrative"

        has_loss_kw = any(kw in full_text.lower() for kw in FINANCIAL_LOSS_KEYWORDS)
        if not has_loss_kw:
            return False, "Financial post lacks YOLO/loss/chaos narrative keywords"

    elif category == "tech":
        for pat in BORING_TECH_PATTERNS:
            if re.search(pat, full_text, re.IGNORECASE):
                return False, f"Boring tech help/vendor question pattern matched: {pat}"

        for pat in BORING_FINANCIAL_PATTERNS:
            if re.search(pat, full_text, re.IGNORECASE):
                return False, f"Boring financial pattern in tech: {pat}"

        if title_clean.endswith('?') and not re.search(r'\b(fired|nuked|dropped|ruined|blunder|fucked|disaster|broken)\b', title_lower):
            return False, "Tech post title is a question without fail/disaster narrative"

        has_tech_kw = any(kw in full_text.lower() for kw in TECH_FAIL_KEYWORDS)
        if not has_tech_kw:
            return False, "Tech post lacks failure/outage/workplace screwup narrative keywords"

    # 4. Personal narrative check: must contain first-person pronouns
    if not re.search(r'\b(i|my|me|myself|we|our|i\'m|i\'ve|i\'d|i\'ll)\b', full_text, re.IGNORECASE):
        return False, "Lacks first-person narrative pronouns (likely third-party news or commentary)"

    return True, "Valid"

def fetch_reddit_story(target_category="finance"):
    """Attempt to fetch a narrative story from Reddit RSS, favouring the latest entries while respecting the 1/3 split."""
    fin_subs = list(FINANCIAL_SUBREDDITS)
    random.shuffle(fin_subs)
    tech_subs = list(TECH_SUBREDDITS)
    random.shuffle(tech_subs)
    gen_subs = list(GENERAL_SUBREDDITS)
    random.shuffle(gen_subs)

    # Prioritise subreddits based on target category
    if target_category == "finance":
        subreddits = [(s, "finance") for s in fin_subs] + [(s, "tech") for s in tech_subs] + [(s, "lifestory") for s in gen_subs]
    elif target_category == "tech":
        subreddits = [(s, "tech") for s in tech_subs] + [(s, "tech") for s in gen_subs] + [(s, "finance") for s in fin_subs]
    else:
        subreddits = [(s, "lifestory") for s in gen_subs] + [(s, "tech") for s in tech_subs] + [(s, "finance") for s in fin_subs]

    conn = get_db()

    # Favour the newest submissions first ('new'), falling back to 'hot' if no qualifying stories are found
    feed_types = ["new", "hot"]

    for feed_type in feed_types:
        for idx, (sub, cat) in enumerate(subreddits):
            if idx > 0 or feed_type != feed_types[0]:
                time.sleep(2.0)

            url = f"https://www.reddit.com/r/{sub}/{feed_type}.rss"
            print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] Checking r/{sub} ({url})...")
            try:
                req = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
                with urllib.request.urlopen(req, timeout=10) as resp:
                    xml_data = resp.read()

                root = ET.fromstring(xml_data)
                ns = {'atom': 'http://www.w3.org/2005/Atom'}
                entries = root.findall('atom:entry', ns)

                # Prioritise latest entries chronologically by published/updated timestamp
                def entry_timestamp(e):
                    for tag in ('atom:published', 'atom:updated'):
                        el = e.find(tag, ns)
                        if el is not None and el.text:
                            return el.text.strip()
                    return ""

                entries.sort(key=entry_timestamp, reverse=True)

                for entry in entries:
                    title_el = entry.find('atom:title', ns)
                    title = title_el.text.strip() if title_el is not None else ""

                    author_el = entry.find('atom:author/atom:name', ns)
                    author = author_el.text.replace('/u/', '').strip() if author_el is not None else "anon"
                    if author.lower() in ['automoderator', 'reddit', 'deleted']:
                        author = random.choice(FUNNY_NICKNAMES)

                    published_el = entry.find('atom:published', ns)
                    if published_el is None or not published_el.text:
                        published_el = entry.find('atom:updated', ns)
                    source_timestamp = published_el.text.strip() if published_el is not None and published_el.text else ""

                    content_el = entry.find('atom:content', ns)
                    raw_content = content_el.text if content_el is not None else ""
                    body = clean_reddit_text(raw_content)

                    # Skip empty or removed content
                    if not body or any(k in body.lower() for k in ['[removed]', '[deleted]']):
                        continue

                    # Run screening filter
                    is_valid, reject_reason = is_candidate_story_valid(title, body, sub, category=cat)
                    if not is_valid:
                        continue

                    full_content = f"{title}\n\n{body}".strip()
                    length = len(full_content)

                    # Ideal length check (250 - 3000 chars)
                    if length < 250:
                        continue

                    if length > 3000:
                        # Clean truncation at last sentence before 2960 chars
                        truncated = full_content[:2960]
                        last_period = max(truncated.rfind('.'), truncated.rfind('!'), truncated.rfind('?'))
                        if last_period > 1200:
                            full_content = truncated[:last_period + 1] + " [Continued...]"
                        else:
                            full_content = truncated.rstrip() + "..."

                    # Check duplicate using poster username and source timestamp
                    if is_story_duplicate(conn, title, full_content, author=author, source_timestamp=source_timestamp):
                        print(f"  Skipping duplicate ({author} @ {source_timestamp}): '{title[:50]}...'")
                        continue

                    conn.close()
                    print(f"Successfully fetched Reddit story from r/{sub} ({feed_type}) by @{author} ({len(full_content)} chars)")
                    return author[:25], full_content, source_timestamp

            except urllib.error.HTTPError as e:
                print(f"  HTTP error from r/{sub} ({feed_type}): {e.code} ({e.reason})")
                if e.code == 429:
                    retry_reset = e.headers.get('x-ratelimit-reset') or e.headers.get('Retry-After')
                    wait_time = min(float(retry_reset), 30.0) if (retry_reset and retry_reset.replace('.', '', 1).isdigit()) else 10.0
                    print(f"  Reddit rate limit hit. Pausing for {wait_time:.1f}s...")
                    time.sleep(wait_time)
            except Exception as e:
                print(f"  Error fetching r/{sub} ({feed_type}): {e}")

    conn.close()
    return None, None, None

def http_json(url):
    req = urllib.request.Request(url, headers={
        'User-Agent': SOURCE_USER_AGENT,
        'Accept': 'application/json',
    })
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.load(resp)

def compose_story(title, body):
    """Join a title and body, and keep the length the Reddit fetcher used to require."""
    full_content = f"{title}\n\n{body}".strip()
    if len(full_content) < 250:
        return None
    if len(full_content) > 3000:
        truncated = full_content[:2960]
        last_period = max(truncated.rfind('.'), truncated.rfind('!'), truncated.rfind('?'))
        if last_period > 1200:
            full_content = truncated[:last_period + 1] + " [Continued...]"
        else:
            full_content = truncated.rstrip() + "..."
    return full_content

def consider_story(conn, title, body, author, source_timestamp, community, category):
    """Return a saveable story tuple, or None when this post should be skipped."""
    if not body or any(k in body.lower() for k in ('[removed]', '[deleted]')):
        return None
    is_valid, _reason = is_candidate_story_valid(title, body, community, category=category)
    if not is_valid:
        return None
    full_content = compose_story(title, body)
    if not full_content:
        return None
    if is_story_duplicate(conn, title, full_content, author=author, source_timestamp=source_timestamp):
        print(f"  Skipping duplicate ({author} @ {source_timestamp}): '{title[:50]}...'")
        return None
    return author[:25], full_content, source_timestamp, category

def fetch_lemmy_story(target_category="lifestory"):
    """Read recent posts from Lemmy communities (local and federated) in this run's category."""
    communities = [item for item in LEMMY_COMMUNITIES if item[1] == target_category]
    random.shuffle(communities)
    conn = get_db()
    try:
        for idx, (name, category) in enumerate(communities):
            if idx:
                time.sleep(1.0)
            url = (
                f"{LEMMY_INSTANCE}/api/v3/post/list?community_name={urllib.parse.quote(name)}"
                "&sort=New&limit=50&type_=All"
            )
            print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] Checking Lemmy !{name} ({url})...")
            try:
                data = http_json(url)
            except urllib.error.HTTPError as e:
                print(f"  HTTP error from !{name}: {e.code} ({e.reason})")
                continue
            except Exception as e:
                print(f"  Error fetching !{name}: {e}")
                continue
            for view in data.get('posts') or []:
                post = view.get('post') or {}
                creator = view.get('creator') or {}
                title = (post.get('name') or '').strip()
                body = clean_reddit_text(post.get('body') or '')
                author = (creator.get('name') or 'anon').strip() or 'anon'
                if author.lower() in ('automoderator', 'deleted', 'mod'):
                    author = random.choice(FUNNY_NICKNAMES)
                found = consider_story(
                    conn, title, body, author,
                    (post.get('published') or '').strip(),
                    name, category,
                )
                if found:
                    nickname, full_content, source_timestamp, category = found
                    print(f"Successfully fetched Lemmy story from !{name} by @{nickname} ({len(full_content)} chars)")
                    return nickname, full_content, source_timestamp, category
    finally:
        conn.close()
    return None, None, None, None

def fetch_hn_story(target_category="lifestory"):
    """Read recent Ask HN posts. Link-only front-page items have no story body.

    Used on lifestory and tech cycles; posts are scored and stored under target_category.
    """
    if target_category not in ("lifestory", "tech"):
        return None, None, None, None
    print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] Checking Hacker News Ask ({HN_API}/askstories.json)...")
    try:
        story_ids = http_json(f"{HN_API}/askstories.json") or []
    except Exception as e:
        print(f"  Error fetching Hacker News ask list: {e}")
        return None, None, None, None

    conn = get_db()
    try:
        for idx, story_id in enumerate(story_ids[:HN_ASK_LOOKAHEAD]):
            if idx:
                time.sleep(0.15)
            try:
                item = http_json(f"{HN_API}/item/{story_id}.json") or {}
            except Exception as e:
                print(f"  Error fetching Hacker News item {story_id}: {e}")
                continue
            if item.get('dead') or item.get('deleted'):
                continue
            title = (item.get('title') or '').strip()
            body = clean_reddit_text(item.get('text') or '')
            author = (item.get('by') or 'anon').strip() or 'anon'
            posted = item.get('time')
            source_timestamp = ""
            if posted:
                source_timestamp = datetime.fromtimestamp(posted, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
            # Score and store under target_category so tech runs apply tech filters.
            found = consider_story(conn, title, body, author, source_timestamp, 'hackernews', target_category)
            if found:
                nickname, full_content, source_timestamp, got_category = found
                print(f"Successfully fetched Hacker News story #{story_id} by @{nickname} ({len(full_content)} chars)")
                return nickname, full_content, source_timestamp, got_category
    finally:
        conn.close()
    return None, None, None, None

def generate_ai_story(category="finance"):
    """Fallback: Generate an original, dynamic story via NVIDIA LLM adhering to 1/3 split."""
    if not NVIDIA_API_KEY:
        print("No NVIDIA API key configured for AI fallback.")
        return None, None

    if category == "finance":
        prompt_theme = random.choice(FINANCIAL_FALLBACK_PROMPTS)
    elif category == "tech":
        prompt_theme = random.choice(TECH_FALLBACK_PROMPTS)
    else:
        prompt_theme = random.choice(LIFESTORY_FALLBACK_PROMPTS)

    full_prompt = (
        f"{prompt_theme}\n"
        "Requirements:\n"
        "- Write in first person (casual, humorous, Reddit TIFU / confession style).\n"
        "- Between 600 and 1500 characters.\n"
        "- Believable, funny, chaotic, and self-deprecating with a punchy conclusion.\n"
        "- Do NOT give advice, technical guides, or ask questions.\n"
        "- Do NOT repeat formulas or hardcoded phrases.\n"
        "- Output ONLY the story text directly. No title, no thinking process, no draft notes."
    )

    try:
        raw = llm_client.chat(
            full_prompt,
            system='You are a witty, relatable internet storyteller who writes funny personal mishaps, chaotic work disasters, and degenerate financial blunders. Output ONLY the story text.',
            max_tokens=1500, temperature=0.85, timeout=60, pacing_delay=0,
        )
        if not raw:
            raise RuntimeError('no NVIDIA model currently available')

        # Clean reasoning if present
        text = raw
        if 'thinking process' in text.lower():
            paragraphs = [p.strip() for p in text.split('\n\n') if p.strip()]
            candidates = [p for p in paragraphs if not re.match(r'^(here\'?s|1\.|2\.|3\.|4\.|5\.|\*|-|draft|selected)', p, re.I)]
            if candidates:
                text = candidates[-1]
        text = re.sub(r'^(Story|Draft|Attempt\s*\d*):?\s*', '', text, flags=re.I).strip('"\' ')

        if len(text) >= 200:
            nickname = random.choice(FUNNY_NICKNAMES)
            print(f"Generated fallback AI story ({len(text)} chars) as @{nickname} [Category: {category}]")
            return nickname, text
    except Exception as e:
        print(f"AI story generation fallback error: {e}")

    return None, None

def save_story(nickname, content, is_ai=0, source_timestamp=None):
    """Save the story to stories.db with moderated=0."""
    conn = get_db()

    # Secondary safeguard: prevent saving duplicate stories
    lines = [l.strip() for l in content.split('\n') if l.strip()]
    title = lines[0] if lines else ""
    if is_story_duplicate(conn, title, content, author=nickname, source_timestamp=source_timestamp):
        print(f"Refusing to save duplicate story: '{title[:50]}...'")
        conn.close()
        return None

    cur = conn.cursor()
    cur.execute("PRAGMA table_info(stories)")
    cols = [r['name'] for r in cur.fetchall()]

    insert_cols = ['nickname', 'content', 'moderated']
    insert_vals = [nickname, content, 0]

    if 'is_ai' in cols:
        insert_cols.append('is_ai')
        insert_vals.append(1 if is_ai else 0)
    if 'source_timestamp' in cols:
        insert_cols.append('source_timestamp')
        insert_vals.append(source_timestamp)

    placeholders = ', '.join(['?'] * len(insert_cols))
    col_str = ', '.join(insert_cols)
    cur.execute(f"INSERT INTO stories ({col_str}) VALUES ({placeholders})", insert_vals)
    inserted_id = cur.lastrowid
    conn.commit()
    conn.close()
    flag_str = " [AI-generated]" if is_ai else ""
    ts_str = f" [source_ts: {source_timestamp}]" if source_timestamp else ""
    print(f"Saved story #{inserted_id} by @{nickname}{flag_str}{ts_str} to {DB_PATH} with moderated=0")
    return inserted_id

def clean_ai_comment(raw: str) -> str:
    """Strip chain-of-thought reasoning, meta-analysis, and draft markers from AI comment."""
    if not raw:
        return ""
    text = raw.strip()
    # Strip <think>...</think> blocks
    text = re.sub(r'<think>.*?</think>', '', text, flags=re.DOTALL | re.IGNORECASE).strip()

    meta_patterns = [
        r'\bthe user (?:wants|is asking|is requesting|asks)\b',
        r'\bthinking process\b',
        r'\blet me think\b',
        r'\bi need to (?:write|generate|create)\b',
        r'\bhere is a draft\b',
        r'\bi will write\b',
    ]
    has_meta = any(re.search(p, text, re.IGNORECASE) for p in meta_patterns)

    if has_meta:
        # Check if the actual in-character response was placed in quotes
        quoted = re.findall(r'"([^"\n]{20,500})"', text)
        if quoted:
            text = quoted[-1].strip()
        else:
            paragraphs = [p.strip() for p in text.split('\n\n') if p.strip()]
            candidates = [p for p in paragraphs if not any(re.search(mp, p, re.IGNORECASE) for mp in meta_patterns)]
            if candidates:
                text = candidates[-1]
            elif paragraphs:
                text = paragraphs[-1]

    # Clean leading markers and quotation marks
    text = re.sub(r'^(?:Comment|Draft|Output|Response):\s*', '', text, flags=re.IGNORECASE)
    text = text.strip('"\' \n')

    # Hard rejection if meta reasoning still leaked
    if any(re.search(p, text, re.IGNORECASE) for p in meta_patterns):
        return ""

    return text


def generate_ai_comment(story_content: str, story_category: str = "general") -> tuple[str, str]:
    """Generate a realistic Reddit-style comment for a story."""
    if not NVIDIA_API_KEY:
        return None, None
    
    comment_prompts = [
        f"Write a single Reddit-style comment reacting to this story. Be conversational, use internet slang naturally, maybe ask a follow-up question or share a similar experience. Keep it under 300 chars.\n\nStory: {story_content[:500]}",
        f"Write a funny, slightly cynical Reddit comment on this story. Sound like a real person scrolling at 2am. Under 300 chars.\n\nStory: {story_content[:500]}",
        f"Write a supportive or 'been there' style Reddit comment. Casual, lowercase ok, abbreviations fine. Under 300 chars.\n\nStory: {story_content[:500]}",
        f"Write a skeptical 'this sounds fake but ok' Reddit comment. Under 300 chars.\n\nStory: {story_content[:500]}",
        f"Write a Reddit comment that adds a relevant detail or asks 'what happened next?' Under 300 chars.\n\nStory: {story_content[:500]}",
    ]
    
    prompt = random.choice(comment_prompts)
    
    try:
        raw = llm_client.chat(
            prompt,
            system='You write authentic Reddit comments. Casual, varied tone, real internet voice. DO NOT output thinking processes, reasoning steps, or meta-explanations (never say "The user wants..." or "Let me think"). Output ONLY the direct comment text, no quotes, no attribution.',
            max_tokens=200, temperature=0.9, timeout=30, pacing_delay=0,
        )
        if not raw:
            return None, None
        comment = clean_ai_comment(raw)
        if len(comment) >= 20:
            nickname = random.choice(FUNNY_NICKNAMES)
            return nickname, comment
    except Exception as e:
        print(f"AI comment generation error: {e}")
    
    return None, None


def save_comment(story_id: int, nickname: str, comment: str):
    """Save a comment to the database."""
    conn = get_db()
    cur = conn.cursor()
    cur.execute("""
        INSERT INTO comments (story_id, nickname, comment, moderated)
        VALUES (?, ?, ?, 1)
    """, (story_id, nickname, comment))
    conn.commit()
    conn.close()
    print(f"Saved AI comment by @{nickname} on story #{story_id}")


def maybe_add_ai_comments(story_id: int, story_content: str, category: str):
    """With some probability, add 1-3 AI comments to a newly posted story."""
    # 60% chance to add comments
    if random.random() > 0.6:
        return
    
    num_comments = random.randint(1, 3)
    for _ in range(num_comments):
        time.sleep(random.uniform(0.5, 2.0))  # Stagger them
        nickname, comment = generate_ai_comment(story_content, category)
        if nickname and comment:
            save_comment(story_id, nickname, comment)


def pending_moderation_count():
    """Number of stories still waiting for a moderation verdict."""
    conn = get_db()
    try:
        return conn.execute("SELECT COUNT(*) FROM stories WHERE moderated = 0").fetchone()[0]
    finally:
        conn.close()

PENDING_RECHECK_SECONDS = 600

def main():
    """Run one fetch cycle. Returns False if skipped because stories are awaiting moderation."""
    pending = pending_moderation_count()
    if pending:
        print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] {pending} stor{'y is' if pending == 1 else 'ies are'} still pending moderation; skipping this fetch.")
        return False
    print(f"=== StoryCards Fetcher Started [{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] ===")
    
    # 1/8 chance to skip Reddit and go straight to AI-generated story (mimicking human style, halved from 1/4)
    force_ai = random.random() < 0.125
    
    # 1/3 finance, 1/3 tech & work fails, 1/3 life stories
    roll = random.random()
    if roll < 1.0 / 3.0:
        category = "finance"
    elif roll < 2.0 / 3.0:
        category = "tech"
    else:
        category = "lifestory"

    print(f"Target story category this run: {category.upper()} (1/3 finance, 1/3 tech/work fails, 1/3 life stories)")
    if force_ai:
        print("Forcing AI-generated story this cycle (1/8 chance)")
    if REDDIT_PAUSED:
        print("Reddit fetching is paused.")

    # Lemmy is limited to this run's category. Ask HN is used for life-story
    # and tech runs.
    is_ai = 0
    source_ts = None
    nickname, content = None, None
    if not force_ai and not REDDIT_PAUSED:
        nickname, content, source_ts = fetch_reddit_story(target_category=category)
    elif not force_ai:
        source_order = ['lemmy']
        if category in ('lifestory', 'tech'):
            source_order.append('hackernews')
        random.shuffle(source_order)
        print(f"Source order this run: {', then '.join(source_order)}")
        for source_name in source_order:
            if source_name == 'lemmy':
                nickname, content, source_ts, got_category = fetch_lemmy_story(category)
            else:
                nickname, content, source_ts, got_category = fetch_hn_story(category)
            if content and got_category not in (None, category):
                print(f"Ignoring {source_name} story filed as {got_category}; this run wants {category}.")
                nickname, content, source_ts = None, None, None
                continue
            if content:
                break
            print(f"{source_name} yielded no qualifying story.")

    # Real sources empty, or this cycle was chosen as an AI story.
    if not content:
        if force_ai:
            print(f"Generating AI story as requested ({category})...")
        else:
            print(f"Lemmy and Hacker News yielded no qualifying stories; falling back to dynamic AI generation ({category})...")
        nickname, content = generate_ai_story(category=category)
        is_ai = 1
        source_ts = None

    # 3. Save to database if we have content
    if content and nickname:
        story_id = save_story(nickname, content, is_ai=is_ai, source_timestamp=source_ts)
        if story_id:
            print(f"=== Successfully processed story #{story_id} ===")
            # Possibly add AI comments to the new story
            maybe_add_ai_comments(story_id, content, category)
        else:
            print("=== Story was identified as duplicate and not saved ===")
    else:
        print("=== Warning: No story could be fetched or generated this cycle ===")
    return True

if __name__ == '__main__':
    if '--loop' in sys.argv or '--daemon' in sys.argv:
        print(f"=== Starting StoryCards Fetcher Daemon (Lemmy and Hacker News, Reddit paused, 30m-6h) ===")
        sys.stdout.flush()
        while True:
            ran = True
            try:
                ran = main()
            except Exception as e:
                print(f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] Error in fetch cycle: {e}")

            if ran is False:
                delay_sec = PENDING_RECHECK_SECONDS  # re-check soon; moderation backlog should clear
            else:
                delay_sec = random.randint(1800, 21600) # 30 minutes to 6 hours
            delay_hours = delay_sec / 3600.0
            next_run = datetime.now() + timedelta(seconds=delay_sec)
            print(f"Next fetch scheduled in {delay_hours:.2f} hours (approx. {next_run.strftime('%Y-%m-%d %H:%M:%S')})")
            sys.stdout.flush()
            time.sleep(delay_sec)
    else:
        main()
