"""生成输入面板“拼音”用的词库（Sources/App/Resources/Pinyin/pinyin-dict.txt）。
用法：python3 build_pinyin_dict.py <下载的词库所在目录> <输出文件>

要先下载（都是 MIT 许可）：
  jieba_dict.txt    https://github.com/fxsjy/jieba  jieba/dict.txt            词和词频
  large_pinyin.txt  https://github.com/mozillazg/phrase-pinyin-data           词的读音（多音字读对）
  pinyin.txt        https://github.com/mozillazg/pinyin-data                  单字的全部读音
  kMandarin.txt     同上  kMandarin_8105.txt                                  《通用规范汉字表》8105 字最常用的读音

输出每行：不带声调的拼音（连写，ü 写成 v）<Tab>词<Tab>词频，按拼音排序，同一个拼音里常用的在前。
"""
import sys, os, re, unicodedata

src, out = sys.argv[1], sys.argv[2]
here = os.path.dirname(os.path.abspath(__file__))

WORD_LIMIT = 62000      # 收多少个词（两个字以上）
MIN_WORD_FREQ = 12


def plain(syllable):
    """wèi → wei，lǜ → lv"""
    s = unicodedata.normalize("NFD", syllable.strip().lower())
    s = s.replace("ü", "v")
    s = "".join(c for c in s if not unicodedata.combining(c))
    return s if re.fullmatch(r"[a-z]+", s) else None


def is_han(word):
    return all("一" <= c <= "鿿" for c in word)


# 单字：最常用的读音，和别的读音（最多再收两个）
primary, readings = {}, {}
for line in open(os.path.join(src, "kMandarin.txt"), encoding="utf-8"):
    m = re.match(r"U\+([0-9A-F]+): (\S+)", line)
    if m:
        p = plain(m.group(2).split(",")[0])
        if p:
            primary[chr(int(m.group(1), 16))] = p
for line in open(os.path.join(src, "pinyin.txt"), encoding="utf-8"):
    m = re.match(r"U\+([0-9A-F]+): (\S+)", line)
    if not m:
        continue
    c = chr(int(m.group(1), 16))
    if c not in primary:
        continue
    seen = [primary[c]]
    for r in m.group(2).split(","):
        p = plain(r)
        if p and p not in seen and len(p) > 1:
            seen.append(p)
    readings[c] = seen[:4]

# 词的读音
phrase = {}
for line in open(os.path.join(src, "large_pinyin.txt"), encoding="utf-8"):
    if line.startswith("#") or ":" not in line:
        continue
    word, value = line.split(":", 1)
    parts = [plain(s) for s in value.split("#")[0].split()]
    if len(parts) == len(word) and all(parts):
        phrase[word] = parts


def spell(word):
    """一个字一个音节"""
    if word in phrase:
        return phrase[word]
    if all(c in primary for c in word):
        return [primary[c] for c in word]
    return None


freq = {}
for line in open(os.path.join(src, "jieba_dict.txt"), encoding="utf-8"):
    parts = line.split()
    if len(parts) >= 2 and parts[1].isdigit() and is_han(parts[0]):
        freq[parts[0]] = max(freq.get(parts[0], 0), int(parts[1]))

entries = {}   # (拼音, 词) → 词频


def add(key, word, f):
    # “呣 m”“嗯 n”这种没有韵母的读音不收：打到一半的拼音会被它们拼成怪词
    if key and re.search(r"[aeiouv]", key):
        entries[(key, word)] = max(entries.get((key, word), 0), max(1, f))


# 词：按词频取前面的
words = sorted(((f, w) for w, f in freq.items() if 2 <= len(w) <= 6 and f >= MIN_WORD_FREQ), reverse=True)
count = 0
used = {}   # (字, 读音) → 用这个读音的词的词频加起来
for f, w in words:
    parts = spell(w)
    if not parts:
        continue
    add("".join(parts), w, f)
    for c, r in zip(w, parts):
        used[(c, r)] = used.get((c, r), 0) + f
    count += 1
    if count >= WORD_LIMIT:
        break

# 单字：8105 个规范字都收。多音字不是最常用的那个读音，要有词用到才收（“行”在“银行”里读 hang），
# 排在后面：词频按用到它的词算，不超过这个字本身的三分之一
for c, rs in readings.items():
    f = freq.get(c, 1)
    add(rs[0], c, f)
    for r in rs[1:]:
        if used.get((c, r), 0) > 0:
            add(r, c, min(used[(c, r)], f // 3))
add("en", "嗯", freq.get("嗯", 300))

# 做题、提问时常用的词和说法：词库里没有的补上，已有的把词频提上来
for line in open(os.path.join(here, "pinyin_extra.txt"), encoding="utf-8"):
    parts = line.split("#")[0].split()
    if len(parts) < 2:
        continue
    word, f = parts[0], int(parts[1])
    key = "".join(parts[2:] if len(parts) > 2 else spell(word) or [])
    if not key:
        sys.exit("补充词没有读音：" + word)
    add(key, word, max(f, entries.get((key, word), 0)))

os.makedirs(os.path.dirname(out), exist_ok=True)
with open(out, "w", encoding="utf-8") as f:
    for (key, word), n in sorted(entries.items(), key=lambda e: (e[0][0], -e[1], e[0][1])):
        f.write(f"{key}\t{word}\t{n}\n")
print(len(entries), "条，", os.path.getsize(out) // 1024, "KB")
