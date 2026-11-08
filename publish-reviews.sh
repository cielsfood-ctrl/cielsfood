#!/usr/bin/env bash
# publish-reviews.sh — Notion → data.js automated publisher
# Usage: ./publish-reviews.sh [--dry-run | --sync-cuisines]
#   --dry-run        Fetch, parse, show diff, test Notion PATCH calls,
#                    but do NOT write src/data.js or commit/push.
#   --sync-cuisines  Read the Cuisine multi-select for ALL restaurants in
#                    the Notion DB and refresh the cuisine/cuisines fields
#                    of matching entries in src/data.js (shows diff, asks
#                    approval).
#
# For each restaurant marked "Ready to Publish" in Notion:
#   - New restaurant (name not yet in data.js): added as before.
#   - Existing restaurant: its entry is updated in place to match Notion's
#     current details (cuisine, address, phone, michelin, lat/lng, etc.),
#     rather than being skipped.
# For each "Ready to Publish" review under that restaurant:
#   - No existing review on the same date: appended as a new review.
#   - A review already exists for that (restaurant, date): its ratings,
#     body text, and photos are updated in place to match Notion, keeping
#     its existing review ID.
# Only fields that actually changed are rewritten, and the diff/summary
# reports exactly what changed. Every processed page still gets marked
# Published in Notion, even if data.js needed no changes for it.
# Requires: $NOTION_KEY, curl, python3, git

set -euo pipefail

DRY_RUN=0
SYNC_CUISINES=0
if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN=1
elif [ "${1:-}" = "--sync-cuisines" ]; then
  SYNC_CUISINES=1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_JS="$SCRIPT_DIR/src/data.js"

# All temp files live in the repo directory (resolved from the script's own
# location — ~/cielsfood in the normal setup — never a hardcoded path).
TMP_DIR="$SCRIPT_DIR"
TMP_REST="$TMP_DIR/.tmp-notion-restaurants.json"
TMP_REV="$TMP_DIR/.tmp-notion-reviews.json"
TMP_REST_IDS="$TMP_DIR/.tmp-notion-rest-ids"
TMP_REV_IDS="$TMP_DIR/.tmp-notion-rev-ids"
TMP_CURL="$TMP_DIR/.tmp-notion-curl-response"
TMP_COUNTS="$TMP_DIR/.tmp-notion-counts"

NOTION_REST_DB="298028b6e10280788b1ee47e7cacd57b"
NOTION_REV_DB="298028b6e10280139d12d35f33c66e1f"

# ── Cleanup ───────────────────────────────────────────────────────────────────
cleanup() {
  rm -f "$TMP_REST" "$TMP_REV" "$TMP_REST_IDS" "$TMP_REV_IDS" "$TMP_CURL" "$TMP_COUNTS"
}
trap cleanup EXIT

# ── Prerequisites ─────────────────────────────────────────────────────────────
if [ -z "${NOTION_KEY:-}" ]; then
  echo "Error: NOTION_KEY is not set. Run: export NOTION_KEY=your_key" >&2
  exit 1
fi

for cmd in curl python3 git; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Error: '$cmd' is required but not found." >&2
    exit 1
  fi
done

if [ "$DRY_RUN" = "1" ]; then
  echo ""
  echo "── DRY RUN ───────────────────────────────────────────────────────────"
  echo "  src/data.js will NOT be modified. Git commit/push skipped."
  echo "  Notion PATCH calls will run to test connectivity."
fi

# ── Sync-cuisines mode: refresh cuisine/cuisines fields in data.js ─────────────
if [ "$SYNC_CUISINES" = "1" ]; then
  echo ""
  echo "── Syncing Cuisine values from Notion ────────────────────────────────"

  # No status filter: match every Notion restaurant against data.js by name;
  # pages not yet in data.js are reported and skipped.
  curl -sf -X POST "https://api.notion.com/v1/databases/${NOTION_REST_DB}/query" \
    -H "Authorization: Bearer $NOTION_KEY" \
    -H "Notion-Version: 2022-06-28" \
    -H "Content-Type: application/json" \
    -d '{"page_size":100}' \
    -o "$TMP_REST"

  DATA_JS="$DATA_JS" TMP_REST="$TMP_REST" python3 << 'PYSYNC'
import json, re, os, sys

data_path = os.environ['DATA_JS']
with open(data_path) as f:
    data_js = f.read()
with open(os.environ['TMP_REST']) as f:
    resp = json.load(f)

if resp.get('object') != 'list':
    print('Error: unexpected Notion API response.', file=sys.stderr)
    sys.exit(1)

def get_text(arr):
    return ''.join(t.get('plain_text', '') for t in (arr or []))

def js_str(s):
    return s.strip().replace('\\', '\\\\').replace('"', '\\"')

lines = data_js.split('\n')
changed, unchanged, unmatched = [], [], []

for page in resp['results']:
    props = page.get('properties', {})
    name = get_text((props.get('Restaurant', {}) or {}).get('title') or [])
    if not name:
        continue
    # Cuisine is a multi-select; Notion preserves selection order, so the
    # first tag is the "primary" cuisine shown throughout the site, and the
    # full list backs the Cuisine filter (matches on any selected tag).
    tags = [d.get('name', '') for d in ((props.get('Cuisine', {}) or {}).get('multi_select') or []) if d.get('name')]
    first = tags[0] if tags else ''
    arr = ', '.join(f'"{js_str(t)}"' for t in tags)

    found = False
    for i, line in enumerate(lines):
        m = re.search(r'id: "r\d+", name: "([^"]+)"', line)
        if not m or m.group(1).lower() != js_str(name).lower():
            continue
        found = True
        new_line = line

        cm = re.search(r'cuisine: "([^"]*)"', new_line)
        old_cuisine = cm.group(1) if cm else '(missing)'
        if cm:
            new_line = new_line[:cm.start()] + f'cuisine: "{js_str(first)}"' + new_line[cm.end():]

        csm = re.search(r'cuisines: \[([^\]]*)\]', new_line)
        old_cuisines = csm.group(1) if csm else '(missing)'
        if csm:
            new_line = new_line[:csm.start()] + f'cuisines: [{arr}]' + new_line[csm.end():]
        else:
            cm2 = re.search(r'cuisine: "[^"]*"', new_line)
            if cm2:
                new_line = new_line[:cm2.end()] + f', cuisines: [{arr}]' + new_line[cm2.end():]

        if new_line != line:
            lines[i] = new_line
            changed.append((name, old_cuisine, first, old_cuisines, arr))
        else:
            unchanged.append(name)
        break
    if not found:
        unmatched.append(name)

print('')
print('─' * 62)
print('  CUISINE SYNC SUMMARY')
print('─' * 62)
for name, old_c, new_c, old_arr, new_arr in changed:
    print(f'  [UPDATE] {name}')
    print(f'           cuisine: "{old_c}" → "{new_c}"')
    print(f'           cuisines: [{old_arr}] → [{new_arr}]')
for name in unchanged:
    print(f'  [OK]     {name} — already in sync')
for name in unmatched:
    print(f'  [SKIP]   {name} — in Notion but not in data.js')
print('─' * 62)
print(f'  {len(changed)} updated, {len(unchanged)} already in sync, {len(unmatched)} skipped')
print('─' * 62)

if changed:
    with open(data_path, 'w') as f:
        f.write('\n'.join(lines))
PYSYNC

  echo ""
  echo "── Git diff ──────────────────────────────────────────────────────────"
  git diff src/data.js

  if git diff --quiet src/data.js; then
    echo "  No changes — data.js cuisine values already match Notion."
    exit 0
  fi

  echo ""
  echo "Type 'approve' to commit and push the cuisine sync."
  echo "Type anything else to abort (changes to src/data.js will be reverted)."
  printf "> "
  read -r RESPONSE
  if [ "$RESPONSE" != "approve" ]; then
    echo "Aborted — reverting src/data.js."
    git checkout -- src/data.js
    exit 0
  fi

  echo "  Pulling latest remote changes before commit..."
  git stash
  git pull --rebase origin main
  git stash pop
  git add src/data.js
  git commit -m "Sync restaurant cuisine/cuisines fields from Notion Cuisine property"
  git push origin main
  echo "  Pushed to main."
  exit 0
fi

# ── 1. Fetch from Notion ──────────────────────────────────────────────────────
echo ""
echo "── Fetching from Notion ──────────────────────────────────────────────"

curl -sf -X POST "https://api.notion.com/v1/databases/${NOTION_REST_DB}/query" \
  -H "Authorization: Bearer $NOTION_KEY" \
  -H "Notion-Version: 2022-06-28" \
  -H "Content-Type: application/json" \
  -d '{"filter":{"property":"Status","status":{"equals":"Ready to Publish"}}}' \
  -o "$TMP_REST"

curl -sf -X POST "https://api.notion.com/v1/databases/${NOTION_REV_DB}/query" \
  -H "Authorization: Bearer $NOTION_KEY" \
  -H "Notion-Version: 2022-06-28" \
  -H "Content-Type: application/json" \
  -d '{"filter":{"property":"Status","status":{"equals":"Ready to Publish"}}}' \
  -o "$TMP_REV"

for f in "$TMP_REST" "$TMP_REV"; do
  if ! python3 -c "import json,sys; d=json.load(open('$f')); sys.exit(0 if d.get('object')=='list' else 1)" 2>/dev/null; then
    echo "Error: Unexpected Notion API response:" >&2
    cat "$f" >&2
    exit 1
  fi
done

NREST=$(python3 -c "import json; print(len(json.load(open('$TMP_REST'))['results']))")
NREV=$(python3 -c  "import json; print(len(json.load(open('$TMP_REV'))['results']))")
echo "  Found $NREST restaurant(s) and $NREV review(s) ready to publish."

if [ "$NREST" -eq 0 ] && [ "$NREV" -eq 0 ]; then
  echo "  Nothing to publish."
  exit 0
fi

# ── 2. Parse and update src/data.js ──────────────────────────────────────────
echo ""
echo "── Parsing and updating src/data.js ─────────────────────────────────"

DATA_JS="$DATA_JS" \
TMP_REST="$TMP_REST" \
TMP_REV="$TMP_REV" \
TMP_REST_IDS="$TMP_REST_IDS" \
TMP_REV_IDS="$TMP_REV_IDS" \
TMP_COUNTS="$TMP_COUNTS" \
python3 << 'PYTHON'
import json, re, sys, os

DATA_JS_PATH = os.environ['DATA_JS']
TMP_REST     = os.environ['TMP_REST']
TMP_REV      = os.environ['TMP_REV']
TMP_REST_IDS = os.environ['TMP_REST_IDS']
TMP_REV_IDS  = os.environ['TMP_REV_IDS']
TMP_COUNTS   = os.environ['TMP_COUNTS']

with open(DATA_JS_PATH) as f:
    data_js = f.read()
with open(TMP_REST) as f:
    restaurants_data = json.load(f)
with open(TMP_REV) as f:
    reviews_data = json.load(f)

# ── Helpers ───────────────────────────────────────────────────────────────────

def get_text(arr):
    return ''.join(t.get('plain_text', '') for t in (arr or []))

def parse_urls(arr):
    raw = get_text(arr)
    urls = [p.strip() for p in re.split(r';\s*', raw) if p.strip().startswith('http')]
    return [apply_watermark_transform(u) for u in urls]

# Standard 4:3 crop + watermark overlay applied to every review photo — must
# match the transformation already baked into existing src/data.js URLs.
CLOUDINARY_TRANSFORM = (
    'c_fill,ar_4:3,g_auto/l_cielsfood_watermark/'
    'c_scale,fl_relative,h_0.07,w_0.25/'
    'fl_layer_apply,fl_no_overflow,g_south_east,x_20,y_20/'
)

def apply_watermark_transform(url):
    # Only touch Cloudinary delivery URLs, and only if the watermark layer
    # isn't already present — re-publishing an already-transformed URL
    # (e.g. on a later sync) must not double-stack the transformation.
    if 'res.cloudinary.com' not in url or '/upload/' not in url or 'l_cielsfood_watermark' in url:
        return url
    return url.replace('/upload/', f'/upload/{CLOUDINARY_TRANSFORM}', 1)

def parse_captions(arr):
    raw = get_text(arr)
    return [p.strip() for p in raw.split(';') if p.strip()]

def parse_value(select):
    if not select:
        return 4
    count = (select.get('name') or '').count('£')
    return count if 1 <= count <= 5 else 4

def js_str(s):
    return s.strip().replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n')

def next_rev_id(rest_num, used):
    base = f'rv{rest_num}'
    for ch in 'abcdefghijklmnopqrstuvwxyz':
        cid = f'{base}{ch}'
        if cid not in used:
            return cid
    raise RuntimeError(f'Ran out of review ID letters for {base}')

# ── Read existing state ───────────────────────────────────────────────────────

# Restaurant IDs and names already in data.js
rest_id_nums = [int(m) for m in re.findall(r'id:\s*"r(\d+)"', data_js)]
max_rest_num = max(rest_id_nums) if rest_id_nums else 0

existing_name_to_id = {}
for m in re.finditer(r'\{\s*id:\s*"(r\d+)"[^}]*name:\s*"([^"]+)"', data_js):
    existing_name_to_id[m.group(2).lower()] = m.group(1)

used_rev_ids = set(re.findall(r'id:\s*"(rv\d+\w*)"', data_js))

# Existing reviews, keyed by (restaurantId, date) — the only stable natural
# key available since data.js doesn't store the Notion page ID. Used to
# decide whether a Notion review page is a brand-new review or an update to
# one already published. (If a review's Date is edited in Notion after
# publishing, it will look like a new review rather than an update to the
# old one — an accepted limitation of matching by date.)
existing_review_by_key = {}
for m in re.finditer(r'\{ id: "(rv\d+\w*)", restaurantId: "(r\d+)", date: "([^"]*)"', data_js):
    existing_review_by_key[(m.group(2), m.group(3))] = m.group(1)

def find_matching_brace(text, start_idx):
    """Index of the '}' that closes the '{' at text[start_idx], skipping
    braces inside double-quoted JS strings (honouring \\ escapes)."""
    depth = 0
    in_str = False
    i = start_idx
    n = len(text)
    while i < n:
        c = text[i]
        if in_str:
            if c == '\\':
                i += 2
                continue
            if c == '"':
                in_str = False
        else:
            if c == '"':
                in_str = True
            elif c == '{':
                depth += 1
            elif c == '}':
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return -1

def find_rest_line_idx(lines, name):
    needle = js_str(name).lower()
    for i, line in enumerate(lines):
        m = re.search(r'id: "r\d+", name: "([^"]+)"', line)
        if m and m.group(1).lower() == needle:
            return i
    return None

def replace_quoted_field(line, key, new_value, insert_after_key=None):
    """Replace `key: "..."` in line with new_value (js-escaped). If the
    field is missing and insert_after_key is given, insert it right after
    that field (only if new_value is non-empty). Returns
    (new_line, old_value_or_None, changed)."""
    pat = re.compile(rf'{re.escape(key)}: "([^"]*)"')
    m = pat.search(line)
    if m:
        old = m.group(1)
        if old == new_value:
            return line, old, False
        new_line = line[:m.start()] + f'{key}: "{js_str(new_value)}"' + line[m.end():]
        return new_line, old, True
    if insert_after_key and new_value:
        am = re.search(rf'{re.escape(insert_after_key)}: "[^"]*"', line)
        if am:
            new_line = line[:am.end()] + f', {key}: "{js_str(new_value)}"' + line[am.end():]
            return new_line, None, True
    return line, None, False

def remove_quoted_field(line, key):
    """Strip `, key: "..."` if present and new Notion value is empty."""
    pat = re.compile(rf', {re.escape(key)}: "[^"]*"')
    m = pat.search(line)
    if not m:
        return line, False
    return line[:m.start()] + line[m.end():], True

def replace_num_field(line, key, new_value, is_last):
    """Replace a bare numeric field (lat/lng). is_last=True means it's
    followed by the object's closing '}' rather than a comma."""
    pat = re.compile(rf'{re.escape(key)}: ([^}}]+)\}}') if is_last else re.compile(rf'{re.escape(key)}: ([^,]+),')
    m = pat.search(line)
    if not m:
        return line, None, False
    old_raw = m.group(1).strip()
    try:
        old_f = round(float(old_raw), 6)
    except ValueError:
        old_f = None
    new_f = round(float(new_value), 6) if new_value is not None else None
    if old_f == new_f:
        return line, old_raw, False
    new_str = 'null' if new_value is None else str(new_value)
    if is_last:
        new_line = line[:m.start()] + f'{key}: {new_str} }}' + line[m.end():]
    else:
        new_line = line[:m.start()] + f'{key}: {new_str},' + line[m.end():]
    return new_line, old_raw, True

# ── Build Notion review map: restaurant page ID → [review pages] ──────────────

notion_reviews = {}
for page in reviews_data['results']:
    for rel in (page['properties'].get('Restaurant', {}).get('relation') or []):
        notion_reviews.setdefault(rel['id'], []).append(page)

# ── Process each restaurant ───────────────────────────────────────────────────

lines = data_js.split('\n')

new_rest_entries = []
new_rev_entries  = []
rev_updates      = []   # (rest_id, rev_id, new_block) — in-place review replacements
notion_rest_ids  = []
notion_rev_ids   = []
summary          = []
n_rest_new = n_rest_updated = n_rest_unchanged = 0
n_rev_new = n_rev_updated = n_rev_unchanged = 0

for page in restaurants_data['results']:
    props      = page['properties']
    notion_pid = page['id']
    name       = get_text(props.get('Restaurant', {}).get('title') or [])
    # Cuisine is a multi-select; first tag is the "primary" cuisine shown
    # throughout the site, the full list backs the Cuisine filter.
    cuisine_tags = [d.get('name', '') for d in ((props.get('Cuisine', {}) or {}).get('multi_select') or []) if d.get('name')]
    cuisine    = cuisine_tags[0] if cuisine_tags else ''
    location   = ((props.get('Location', {}).get('select')) or {}).get('name', '')
    place      = (props.get('Address', {}) or {}).get('place') or {}
    address    = place.get('address', '')
    lat        = place.get('lat')
    lng        = place.get('lon')
    url        = (props.get('URL', {}) or {}).get('url') or ''
    phone      = (props.get('Phone', {}) or {}).get('phone_number') or ''
    michelin   = ((props.get('Michelin', {}).get('select')) or {}).get('name', 'None')
    is_new     = name.lower() not in existing_name_to_id

    if is_new:
        max_rest_num += 1
        rest_id = f'r{max_rest_num}'
        lat_s       = str(lat) if lat is not None else 'null'
        lng_s       = str(lng) if lng is not None else 'null'
        phone_field = f', phone: "{js_str(phone)}"' if phone else ''
        cuisines_js = ', '.join(f'"{js_str(c)}"' for c in cuisine_tags)
        new_rest_entries.append(
            f'  {{ id: "{rest_id}", name: "{js_str(name)}", cuisine: "{js_str(cuisine)}", '
            f'cuisines: [{cuisines_js}], '
            f'location: "{location}", address: "{js_str(address)}", '
            f'website: "{url}"{phone_field}, michelin: "{michelin}", '
            f'value: 4, mapX: 0.50, mapY: 0.40, lat: {lat_s}, lng: {lng_s} }}'
        )
        existing_name_to_id[name.lower()] = rest_id
        summary.append(f'\n  [NEW] {name} ({rest_id})')
        summary.append(f'        {", ".join(cuisine_tags) if cuisine_tags else "(no cuisine)"} · {location} · Michelin: {michelin}')
        summary.append(f'        {address}')
        if phone:
            summary.append(f'        Phone: {phone}')
        n_rest_new += 1
    else:
        # Existing restaurant: update its entry in place to match Notion's
        # current details instead of skipping it.
        rest_id = existing_name_to_id[name.lower()]
        idx = find_rest_line_idx(lines, name)
        field_changes = []
        if idx is not None:
            line = lines[idx]
            cuisines_js = ', '.join(f'"{js_str(c)}"' for c in cuisine_tags)

            cm = re.search(r'cuisine: "([^"]*)"', line)
            if cm and cm.group(1) != cuisine:
                field_changes.append(f'cuisine: "{cm.group(1)}" → "{cuisine}"')
                line = line[:cm.start()] + f'cuisine: "{js_str(cuisine)}"' + line[cm.end():]

            csm = re.search(r'cuisines: \[([^\]]*)\]', line)
            if csm:
                if csm.group(1) != cuisines_js:
                    field_changes.append(f'cuisines: [{csm.group(1)}] → [{cuisines_js}]')
                    line = line[:csm.start()] + f'cuisines: [{cuisines_js}]' + line[csm.end():]
            else:
                cm2 = re.search(r'cuisine: "[^"]*"', line)
                if cm2:
                    field_changes.append(f'cuisines: (missing) → [{cuisines_js}]')
                    line = line[:cm2.end()] + f', cuisines: [{cuisines_js}]' + line[cm2.end():]

            line, old, changed = replace_quoted_field(line, 'location', location)
            if changed: field_changes.append(f'location: "{old}" → "{location}"')

            line, old, changed = replace_quoted_field(line, 'address', address)
            if changed: field_changes.append(f'address: "{old}" → "{address}"')

            line, old, changed = replace_quoted_field(line, 'website', url)
            if changed: field_changes.append(f'website: "{old}" → "{url}"')

            if phone:
                line, old, changed = replace_quoted_field(line, 'phone', phone, insert_after_key='website')
                if changed: field_changes.append(f'phone: "{old or "(missing)"}" → "{phone}"')
            else:
                line, removed = remove_quoted_field(line, 'phone')
                if removed: field_changes.append('phone: removed')

            line, old, changed = replace_quoted_field(line, 'michelin', michelin)
            if changed: field_changes.append(f'michelin: "{old}" → "{michelin}"')

            line, old, changed = replace_num_field(line, 'lat', lat, is_last=False)
            if changed: field_changes.append(f'lat: {old} → {lat}')

            line, old, changed = replace_num_field(line, 'lng', lng, is_last=True)
            if changed: field_changes.append(f'lng: {old} → {lng}')

            if field_changes:
                lines[idx] = line

        if field_changes:
            summary.append(f'\n  [UPDATE] {name} ({rest_id}) — restaurant details changed')
            for c in field_changes:
                summary.append(f'        {c}')
            n_rest_updated += 1
        else:
            summary.append(f'\n  [OK]     {name} ({rest_id}) — restaurant details match Notion')
            n_rest_unchanged += 1

    notion_rest_ids.append(f'{notion_pid}\t{name}')
    rest_num = re.search(r'\d+', rest_id).group()

    for rev_page in notion_reviews.get(notion_pid, []):
        rp           = rev_page['properties']
        notion_rev_pid = rev_page['id']
        date         = ((rp.get('Review Date', {}) or {}).get('date') or {}).get('start', '')
        tastiness    = (rp.get('Tastiness',   {}) or {}).get('number') or 0
        specialness  = (rp.get('Specialness', {}) or {}).get('number') or 0
        service      = (rp.get('Service',     {}) or {}).get('number') or 0
        environment  = (rp.get('Environment', {}) or {}).get('number') or 0
        value        = parse_value((rp.get('Value of Money', {}) or {}).get('select'))
        body         = js_str(get_text((rp.get('Review Body', {}) or {}).get('rich_text') or []))
        urls         = parse_urls((rp.get('Image URLs', {}) or {}).get('rich_text') or [])
        captions     = parse_captions((rp.get('Image Captions', {}) or {}).get('rich_text') or [])

        photos = []
        for i, u in enumerate(urls):
            cap = js_str(captions[i]) if i < len(captions) else ''
            photos.append(f'      {{ src: "{u}", caption: "{cap}" }}')

        photo_note = (f'  ⚠ caption count mismatch ({len(urls)} URLs / {len(captions)} captions)'
                      if len(urls) != len(captions) else '')

        # Match against an existing review by (restaurantId, date) — the
        # only stable natural key available (data.js doesn't store the
        # Notion page ID). A Review Date edited after publishing will look
        # like a new review rather than an update to the old one.
        existing_rev_id = existing_review_by_key.get((rest_id, date))

        if existing_rev_id is None:
            rev_id = next_rev_id(rest_num, used_rev_ids)
            used_rev_ids.add(rev_id)
            notion_rev_ids.append(f'{notion_rev_pid}\t{name} — {date}')

            new_rev_entries.append(
                f'  // {rest_id} {name}\n'
                f'  {{ id: "{rev_id}", restaurantId: "{rest_id}", date: "{date}", '
                f'tastiness: {tastiness}, specialness: {specialness}, service: {service}, '
                f'environment: {environment}, value: {value},\n'
                f'    body: "{body}",\n'
                f'    photos: [\n'
                + ',\n'.join(photos) +
                f'\n    ]\n  }}'
            )

            summary.append(f'    [NEW REVIEW] {rev_id}: {date}')
            summary.append(f'    T:{tastiness}  Sp:{specialness}  Sv:{service}  E:{environment}  V:{value}')
            summary.append(f'    Photos: {len(photos)}{photo_note}')
            n_rev_new += 1
        else:
            rev_id = existing_rev_id
            notion_rev_ids.append(f'{notion_rev_pid}\t{name} — {date}')

            new_block = (
                f'{{ id: "{rev_id}", restaurantId: "{rest_id}", date: "{date}", '
                f'tastiness: {tastiness}, specialness: {specialness}, service: {service}, '
                f'environment: {environment}, value: {value},\n'
                f'    body: "{body}",\n'
                f'    photos: [\n'
                + ',\n'.join(photos) +
                f'\n    ]\n  }}'
            )

            old_block = None
            om = re.search(rf'\{{ id: "{re.escape(rev_id)}", restaurantId: "{re.escape(rest_id)}"', data_js)
            if om:
                oe = find_matching_brace(data_js, om.start())
                if oe != -1:
                    old_block = data_js[om.start():oe + 1]

            if old_block == new_block:
                summary.append(f'    [UNCHANGED REVIEW] {rev_id}: {date}')
                n_rev_unchanged += 1
            else:
                rev_updates.append((rest_id, rev_id, new_block))
                summary.append(f'    [UPDATED REVIEW] {rev_id}: {date}')
                summary.append(f'    T:{tastiness}  Sp:{specialness}  Sv:{service}  E:{environment}  V:{value}')
                summary.append(f'    Photos: {len(photos)}{photo_note}')
                n_rev_updated += 1

# ── Patch data.js ─────────────────────────────────────────────────────────────

updated = '\n'.join(lines)

if new_rest_entries:
    insert = ',\n' + ',\n'.join(new_rest_entries)
    if '\n];\n\n// Photo placeholder' not in updated:
        print('Error: could not find RESTAURANTS insertion point in data.js.', file=sys.stderr)
        sys.exit(1)
    updated = updated.replace('\n];\n\n// Photo placeholder',
                               insert + '\n];\n\n// Photo placeholder', 1)

# Apply in-place review updates before appending new reviews, each one
# re-locating its block fresh in the current `updated` text so an earlier
# replacement (which changes length/content) can't shift later offsets.
for rest_id, rev_id, new_block in rev_updates:
    m = re.search(rf'\{{ id: "{re.escape(rev_id)}", restaurantId: "{re.escape(rest_id)}"', updated)
    if not m:
        continue  # defensive — shouldn't happen
    obj_start = m.start()
    obj_end = find_matching_brace(updated, obj_start)
    if obj_end == -1:
        continue  # defensive — malformed data.js, leave untouched
    updated = updated[:obj_start] + new_block + updated[obj_end + 1:]

if new_rev_entries:
    insert = ',\n\n' + ',\n\n'.join(new_rev_entries)
    if '\n];\n\n// Personal favourite' not in updated:
        print('Error: could not find REVIEWS insertion point in data.js.', file=sys.stderr)
        sys.exit(1)
    updated = updated.replace('\n];\n\n// Personal favourite',
                               insert + '\n];\n\n// Personal favourite', 1)

with open(DATA_JS_PATH, 'w') as f:
    f.write(updated)

# ── Write Notion IDs for shell PATCH step ─────────────────────────────────────
# One "page_id<TAB>label" per line, each line newline-terminated. The trailing
# newline matters: `while read` skips a final unterminated line, which silently
# dropped the last entry from the PATCH loop. Every processed page (new,
# updated, or unchanged) is written here — all of them get marked Published.

with open(TMP_REST_IDS, 'w') as f:
    for line in notion_rest_ids:
        f.write(line + '\n')
with open(TMP_REV_IDS, 'w') as f:
    for line in notion_rev_ids:
        f.write(line + '\n')

with open(TMP_COUNTS, 'w') as f:
    f.write(f'REST_NEW={n_rest_new}\n')
    f.write(f'REST_UPDATED={n_rest_updated}\n')
    f.write(f'REST_UNCHANGED={n_rest_unchanged}\n')
    f.write(f'REV_NEW={n_rev_new}\n')
    f.write(f'REV_UPDATED={n_rev_updated}\n')
    f.write(f'REV_UNCHANGED={n_rev_unchanged}\n')

# ── Print summary ─────────────────────────────────────────────────────────────

print('')
print('─' * 62)
print('  CHANGES SUMMARY')
print('─' * 62)
for line in summary:
    print(line)
print('─' * 62)
print(f'  Restaurants: {n_rest_new} new, {n_rest_updated} updated, {n_rest_unchanged} unchanged')
print(f'  Reviews:     {n_rev_new} new, {n_rev_updated} updated, {n_rev_unchanged} unchanged')
print('─' * 62)
if updated == data_js:
    print('  No actual content changes — data.js already matched Notion.')
print('─' * 62)

PYTHON

# The Python step always writes these now (every processed page — new,
# updated, or unchanged — needs to be marked Published below), but keep the
# guard as cheap insurance against an unexpected early exit.
[ -f "$TMP_REST_IDS" ] || : > "$TMP_REST_IDS"
[ -f "$TMP_REV_IDS" ]  || : > "$TMP_REV_IDS"
[ -f "$TMP_COUNTS" ]   || : > "$TMP_COUNTS"

# ── 3. Show diff and prompt for approval ─────────────────────────────────────
echo ""
echo "── Git diff ──────────────────────────────────────────────────────────"
git diff src/data.js

if [ "$DRY_RUN" = "1" ]; then
  echo ""
  echo "── [DRY RUN] Reverting src/data.js ──────────────────────────────────"
  git checkout -- src/data.js
  echo "  src/data.js reverted — no changes written."
elif git diff --quiet src/data.js; then
  echo ""
  echo "  No content changes — data.js already matches Notion for every"
  echo "  Ready-to-Publish entry. Skipping commit; still marking Notion"
  echo "  statuses as Published below."
else
  echo ""
  echo "Type 'approve' to commit, push, and mark Published in Notion."
  echo "Type anything else to abort (changes to src/data.js will be reverted)."
  printf "> "
  read -r RESPONSE

  if [ "$RESPONSE" != "approve" ]; then
    echo "Aborted — reverting src/data.js."
    git checkout -- src/data.js
    exit 0
  fi

  # ── 4. Commit and push ──────────────────────────────────────────────────────
  echo ""
  echo "── Committing and pushing ────────────────────────────────────────────"

  # shellcheck disable=SC1090 — written by the Python step above, trusted content.
  . "$TMP_COUNTS"
  MSG="Publish from Notion: ${REST_NEW:-0} new/${REST_UPDATED:-0} updated restaurant(s), ${REV_NEW:-0} new/${REV_UPDATED:-0} updated review(s)"

  echo "  Pulling latest remote changes before commit..."
  git stash
  git pull --rebase origin main
  git stash pop

  git add src/data.js
  git commit -m "$MSG"

  git push origin main
  echo "  Pushed to main."
fi

# ── 5. Mark Published in Notion ───────────────────────────────────────────────
# Guard: create the ID files if they don't exist so the read loops below can't
# crash with a missing-file error.
[ -f "$TMP_REST_IDS" ] || : > "$TMP_REST_IDS"
[ -f "$TMP_REV_IDS" ]  || : > "$TMP_REV_IDS"

echo ""
if [ "$DRY_RUN" = "1" ]; then
  echo "── [DRY RUN] Testing Notion PATCH calls ──────────────────────────────"
else
  echo "── Marking as Published in Notion ───────────────────────────────────"
fi

PATCH_BODY='{"properties":{"Status":{"status":{"name":"Published"}}}}'
PATCH_FAILED=0

# ── PATCH helper: one call with one retry, full output on failure ─────────────
# Always returns 0 so a failed PATCH never aborts the loop under `set -e` —
# failures are recorded in PATCH_FAILED and the loop continues to the next entry.
notion_patch() {
  local kind="$1"
  local page_id="$2"
  local label="${3:-$page_id}"
  local attempt http_code result status

  for attempt in 1 2; do
    http_code=$(curl -s \
      -o "$TMP_CURL" \
      -w "%{http_code}" \
      -X PATCH "https://api.notion.com/v1/pages/${page_id}" \
      -H "Authorization: Bearer $NOTION_KEY" \
      -H "Notion-Version: 2022-06-28" \
      -H "Content-Type: application/json" \
      -d "$PATCH_BODY")
    result=$(cat "$TMP_CURL" 2>/dev/null || echo "")

    status=$(echo "$result" | python3 -c \
      "import json,sys; d=json.load(sys.stdin); print(d.get('properties',{}).get('Status',{}).get('status',{}).get('name','?'))" \
      2>/dev/null || echo "parse-error")

    if [ "$status" = "Published" ]; then
      if [ "$attempt" -eq 1 ]; then
        echo "  OK  ${kind} '${label}' (${page_id}) → Published"
      else
        echo "  OK  ${kind} '${label}' (${page_id}) → Published (succeeded on retry)"
      fi
      return 0
    fi

    echo "  FAIL  ${kind} '${label}' (${page_id})" >&2
    echo "        Attempt ${attempt} — HTTP ${http_code} | parsed status: '${status}'" >&2
    echo "        Response body:" >&2
    echo "$result" | python3 -c \
      "import json,sys
try:
    d=json.load(sys.stdin)
    print('        ' + json.dumps(d, indent=2).replace('\n', '\n        '))
except Exception:
    import sys as _s; print('        (unparseable) ' + open('${TMP_CURL}').read())" >&2

    if [ "$attempt" -eq 1 ]; then
      echo "        Retrying in 3s..." >&2
      sleep 3
    fi
  done

  echo "" >&2
  echo "  ERROR ${kind} '${label}' (${page_id}) — failed after retry, continuing with next entry." >&2
  echo "        Mark it Published manually in Notion to prevent re-processing." >&2
  PATCH_FAILED=1
  return 0
}

# Lines are "page_id<TAB>label". The `|| [ -n "$page_id" ]` guard processes a
# final line even if it lacks a trailing newline — previously the last entry
# of each file was silently skipped, so only the first restaurant/review of a
# multi-entry publish was marked Published.
while IFS=$'\t' read -r page_id label || [ -n "$page_id" ]; do
  [ -z "$page_id" ] && continue
  notion_patch "Restaurant" "$page_id" "$label"
done < "$TMP_REST_IDS"

while IFS=$'\t' read -r page_id label || [ -n "$page_id" ]; do
  [ -z "$page_id" ] && continue
  notion_patch "Review    " "$page_id" "$label"
done < "$TMP_REV_IDS"

# ── Done ──────────────────────────────────────────────────────────────────────
echo ""
echo "── Done ──────────────────────────────────────────────────────────────"
if [ "$PATCH_FAILED" -eq 1 ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "  [DRY RUN] One or more PATCH calls failed — see errors above."
  else
    echo "  Site updated. WARNING: one or more Notion PATCH calls failed."
    echo "  Pages still marked 'Ready to Publish' will be re-fetched on the next"
    echo "  run but skipped (already in data.js). Mark them Published manually."
  fi
  echo ""
  exit 1
else
  if [ "$DRY_RUN" = "1" ]; then
    echo "  [DRY RUN] All PATCH calls succeeded. Run without --dry-run to publish."
  else
    echo "  Site updated and Notion statuses set to Published."
  fi
fi
echo ""
