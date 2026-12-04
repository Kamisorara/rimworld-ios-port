# 定位两份同名 .NET 程序集（如新旧 Steam 游戏件、新旧 PortMobile.dll）里不同字节的归属：
# PE 校验和、#~ 元数据表、#Strings / #US / #GUID / #Blob 各堆；命中 #Strings 时给出那条字符串。
# 游戏版本升级规程（docs/GAME-VERSION-UPGRADE.md §3）用它判"差异是不是只是版本戳/MVID/校验和"；
# #~ 命中的偏移可以喂给 scripts/mdtables-diff 定位到具体表行。只读分析，不改文件。
# 用法：python scripts/metadiff.py <old.dll> <new.dll>
import struct
import sys

old, new = sys.argv[1], sys.argv[2]
a = open(old, "rb").read()
b = open(new, "rb").read()


def streams(buf):
    pe = struct.unpack_from("<I", buf, 0x3C)[0]
    nsec = struct.unpack_from("<H", buf, pe + 6)[0]
    opt = pe + 24
    magic = struct.unpack_from("<H", buf, opt)[0]
    ddir = opt + (112 if magic == 0x20B else 96)
    cli_rva = struct.unpack_from("<I", buf, ddir + 14 * 8)[0]
    optsz = struct.unpack_from("<H", buf, pe + 20)[0]
    secs = []
    for k in range(nsec):
        o = opt + optsz + k * 40
        vsz, va, rsz, raw = struct.unpack_from("<IIII", buf, o + 8)
        secs.append((va, max(vsz, rsz), raw))

    def off(rva):
        for va, sz, raw in secs:
            if va <= rva < va + sz:
                return rva - va + raw
        raise ValueError(hex(rva))

    cli = off(cli_rva)
    md = off(struct.unpack_from("<I", buf, cli + 8)[0])  # CLI 头里的 MetaData RVA
    assert buf[md:md + 4] == b"BSJB"
    ver_len = struct.unpack_from("<I", buf, md + 12)[0]  # Signature(4) Major(2) Minor(2) Reserved(4) Length(4)
    p = md + 16 + ((ver_len + 3) & ~3)
    nstreams = struct.unpack_from("<H", buf, p + 2)[0]
    p += 4
    out = {}
    for _ in range(nstreams):
        soff, size = struct.unpack_from("<II", buf, p)
        q = p + 8
        name = buf[q:q + 32].split(b"\0", 1)[0].decode()
        p = (q + len(name) + 1 + 3) & ~3
        out[name] = (md + soff, size)
    return out


sa, sb = streams(a), streams(b)
print("streams (start, size):")
for name in sorted(sa, key=lambda n: sa[n][0]):
    print(f"  {name:8} old 0x{sa[name][0]:06x} +{sa[name][1]:6x}   new 0x{sb[name][0]:06x} +{sb[name][1]:6x}")


def where(st, pos):
    for name, (start, size) in st.items():
        if start <= pos < start + size:
            return f"{name}+0x{pos - start:x}"
    return "outside metadata streams"


diffs = [i for i in range(min(len(a), len(b))) if a[i] != b[i]]
print(f"differing bytes: {len(diffs)}")
runs = []
for i in diffs:
    if runs and i == runs[-1][1] + 1:
        runs[-1][1] = i
    else:
        runs.append([i, i])
for s, e in runs:
    print(f"  file 0x{s:06x}-0x{e:06x} ({e - s + 1} B): old {a[s:e + 1].hex()}  new {b[s:e + 1].hex()}  -> old {where(sa, s)} / new {where(sb, s)}")


def strings_at(buf, st, pos):
    start, size = st["#Strings"]
    if not (start <= pos < start + size):
        return None
    i = buf.rfind(b"\0", start, pos) + 1
    j = buf.index(b"\0", pos)
    return i - start, buf[i:j]


for s, e in runs:
    for tag, buf, st in (("old", a, sa), ("new", b, sb)):
        r = strings_at(buf, st, s)
        if r:
            shown = r[1].decode("utf-8", "replace").encode("ascii", "backslashreplace").decode()
            print(f"  {tag} #Strings[0x{r[0]:x}] = {shown!r}")
