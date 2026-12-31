#!/usr/bin/env node
// No packages or network. Inputs: lucide-static 1.67.0, CLDR annotations + derived
// 49.0.0 and emoji-test.txt 18.0. Pass their prepared directory as argv[2] or
// SINCE_ICON_DATA_INPUTS.
import { readFileSync, readdirSync, mkdirSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const rawInput = process.argv[2] ?? process.env.SINCE_ICON_DATA_INPUTS;
if (!rawInput || rawInput === '-h' || rawInput === '--help') {
  console.error('Usage: node App/scripts/generate-icon-data.mjs <inputs-directory>');
  console.error('Or set SINCE_ICON_DATA_INPUTS to the prepared Lucide/CLDR/Emoji directory.');
  process.exit(rawInput === '-h' || rawInput === '--help' ? 0 : 2);
}
const input = resolve(rawInput);
const resources = join(root, 'SinceKit/Sources/SinceKit/Resources');
const sha = data => createHash('sha256').update(data).digest('hex');
const pins = {
  'lucide-static/package/package.json': 'e6301439a7c7259ee5c23702878f72367447e9bedfef6a61117d0682423e164a',
  'lucide-static/package/tags.json': '9d877fc6f12a95334ed5cb592ea98e28daec9199e5b062b2055c4d7fe9a6a1ce',
  'cldr-annotations-full/package/annotations/en/annotations.json': '6b6b6e0e5f211bc31cf3fa39f385d80dea6cd19ee19bbc6db9071fce3ae5d360',
  'cldr-annotations-full/package/annotations/ru/annotations.json': '21120cb44093843460276e571d1671a322f2bd2399cceaab4531d362ad75f62a',
  'cldr-annotations-derived-full/package/annotationsDerived/en/annotations.json': '7aad034f689cb6553f8d7366bfee8c4ea2818c7776907bc5118aab575223dea3',
  'cldr-annotations-derived-full/package/annotationsDerived/ru/annotations.json': '8635ba86d806f938a9948b4cf3bc4a6013eeb95d6b54f108519aed37bca97db5',
  'emoji-test.txt': '8f3735cda1f92a779d78af67cf86066bb1f07143dc22f2ac29394d9bc57ab21a'
};
for (const [path, digest] of Object.entries(pins)) {
  if (sha(readFileSync(join(input, path))) !== digest) throw new Error(`Input SHA-256 mismatch: ${path}`);
}
const iconsPath = join(input, 'lucide-static/package/icons');
const tree = createHash('sha256');
for (const name of readdirSync(iconsPath).filter(n => n.endsWith('.svg')).sort()) {
  tree.update(name).update('\0').update(readFileSync(join(iconsPath, name))).update('\0');
}
if (tree.digest('hex') !== '0f17640e1a3bf6ce866ffee7ee8bbad83c6dec7712f0e4c2d2ad521424eff4d9') throw new Error('Lucide SVG tree SHA-256 mismatch');

// Curated picker categories. Existing Lucide glyphs are included under their
// upstream names; existing UI asset names/weights remain unchanged.
const categories = {
  'Meetings': `calendar calendar-days calendar-check calendar-clock calendar-plus clock timer
    users user user-round user-plus contact handshake presentation video camera mic mic-off headphones
    audio-lines message-circle messages-square message-square phone phone-call mail inbox send bell
    megaphone speech book-open check check-check circle-check
    circle-question-mark circle-alert info circle-play pencil`,
  'Work & finance': `briefcase building building-complex landmark factory store shopping-bag shopping-cart
    wallet credit-card banknote coins dollar-sign euro receipt receipt-text
    chart-column chart-pie chart-line trending-up target goal rocket lightbulb brain network workflow git-branch
    code terminal database server hard-drive laptop monitor smartphone globe search settings settings-2 sliders-horizontal
    lock lock-open key shield shield-check scale calculator percent file-text folder archive paperclip link`,
  'Objects': `house lamp-desk sofa armchair bed cooking-pot utensils coffee wine beer
    glass-water pizza cake gift package box scissors ruler wrench hammer screw
    paintbrush palette pen-tool brush eraser book bookmark newspaper scroll-text file image guitar file-music
    disc-3 plug battery printer keyboard mouse watch umbrella shirt crown gem diamond
    panel-left chevron-left chevron-right chevrons-up-down arrow-up arrow-down trash-2 copy ellipsis corner-down-left loader-circle x triangle-alert`,
  'Nature & travel': `sun moon cloud cloud-sun cloud-rain cloud-lightning snowflake rainbow wind flame droplet waves-horizontal
    leaf tree-pine trees flower flower-2 sprout mountain mountain-snow earth map map-pin compass route
    navigation plane train-front bus car bike ship sailboat tent luggage backpack ticket hotel flag anchor
    footprints bird cat dog fish rabbit turtle bug feather paw-print shell`,
  'Activity': `activity heart heart-pulse dumbbell trophy medal award star sparkles zap infinity face-slightly-smiling face-grinning face-slightly-frowning
    gamepad-2 dice-5 puzzle drum volleyball rugby-ball goal accessibility person-standing hand thumbs-up
    thumbs-down move play pause skip-forward repeat shuffle volume-2 eye eye-off focus scan qr-code scan-line
    circle-dot circle square triangle hexagon octagon cross plus minus equal rotate-cw refresh-cw upload download`
};
const tags = JSON.parse(readFileSync(join(input, 'lucide-static/package/tags.json'), 'utf8'));
const used = new Set();
const icons = [];
for (const [category, names] of Object.entries(categories)) {
  for (const name of names.trim().split(/\s+/)) {
    if (used.has(name)) continue;
    if (!tags[name] && name !== 'trash-2') throw new Error(`Unknown curated Lucide name: ${name}`);
    used.add(name);
    // The shipped trash-2 SVG is a legacy alias; tags.json calls it trash.
    icons.push({ name, category, tags: tags[name] ?? tags.trash });
  }
}

const normalize = emoji => emoji.replaceAll('\uFE0F', '');
function annotations(language) {
  const base = JSON.parse(readFileSync(join(input, `cldr-annotations-full/package/annotations/${language}/annotations.json`), 'utf8')).annotations.annotations;
  const derived = JSON.parse(readFileSync(join(input, `cldr-annotations-derived-full/package/annotationsDerived/${language}/annotations.json`), 'utf8')).annotationsDerived.annotations;
  return new Map(Object.entries({ ...derived, ...base }).map(([emoji, annotation]) => [normalize(emoji), annotation]));
}
const en = annotations('en'), ru = annotations('ru');
const valid = [], emoji = [];
let group;
for (const line of readFileSync(join(input, 'emoji-test.txt'), 'utf8').split('\n')) {
  if (line.startsWith('# group: ')) group = line.slice(9).trim();
  const match = line.match(/^([0-9A-F ]+)\s*; fully-qualified\s*#/);
  if (!match) continue;
  const points = match[1].trim().split(/\s+/).map(n => parseInt(n, 16));
  const value = String.fromCodePoint(...points);
  valid.push(value);
  if (points.some(n => n >= 0x1F3FB && n <= 0x1F3FF)) continue;
  const english = en.get(normalize(value)), russian = ru.get(normalize(value));
  if (!english?.tts?.[0] || !russian?.tts?.[0] || !english.default || !russian.default) throw new Error(`Missing CLDR annotation: ${value}`);
  emoji.push([value, group, english.tts[0], english.default, russian.tts[0], russian.default]);
}
if (valid.length !== 3963 || emoji.length !== 1923) throw new Error('Unexpected emoji counts');

// Validate everything before changing any output; outputs contain no timestamps.
function write(path, data) { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, data); }
for (const icon of icons) {
  const asset = `lucide-${icon.name}`;
  const directory = join(resources, 'Icons.xcassets', `${asset}.imageset`);
  write(join(directory, `${asset}.svg`), readFileSync(join(iconsPath, `${icon.name}.svg`)));
  write(join(directory, 'Contents.json'), JSON.stringify({ images: [{ filename: `${asset}.svg`, idiom: 'universal' }], info: { author: 'xcode', version: 1 }, properties: { 'preserves-vector-representation': true, 'template-rendering-intent': 'template' } }, null, 2) + '\n');
}
write(join(resources, 'IconData/lucide-icons.json'), JSON.stringify(icons, null, 2) + '\n');
write(join(resources, 'IconData/emoji.json'), JSON.stringify(emoji) + '\n');
write(join(resources, 'IconData/emoji-valid.txt'), valid.join('\n') + '\n');
console.log(`Generated ${icons.length} Lucide icons, ${emoji.length} picker emoji, ${valid.length} RGI sequences.`);
