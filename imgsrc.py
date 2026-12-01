#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""imgsrc.py - 只读访问 teslacam.img 里的文件 (不 mount、不写镜像)

用途
----
虚拟U盘由 gadget 独占导出给车机, Linux 侧不能再 mount (exFAT 非日志, 双挂载互毁)。
但 backing 文件本身能被只读打开: 本模块按 exFAT 规范解析引导扇区 / FAT / 目录项,
给出「文件是否存在、多大、多大时间、按字节区间读」, 供网页取流层直接回源。

安全
----
全程 os.pread 只读, 不写镜像、不碰 UDC、不挂载。
os.pread 本身线程安全; 目录树与簇链结果做短缓存(默认 20 秒), 降低重复遍历。
"""
import os
import struct
import threading
import time

CACHE_TTL = float(os.environ.get("TSF_IMG_SRC_TTL", "20"))


class Entry:
    __slots__ = ("name", "is_dir", "cluster", "size", "vdl", "mtime", "no_fat_chain", "valid")

    def __init__(self, name, is_dir, cluster, size, vdl, mtime, no_fat_chain, valid):
        self.name = name
        self.is_dir = is_dir
        self.cluster = cluster
        self.size = size
        self.vdl = vdl
        self.mtime = mtime
        self.no_fat_chain = no_fat_chain
        self.valid = valid


def _dos_time(raw):
    if not raw:
        return 0
    sec = (raw & 0x1F) * 2
    minute = (raw >> 5) & 0x3F
    hour = (raw >> 11) & 0x1F
    day = (raw >> 16) & 0x1F
    month = (raw >> 21) & 0x0F
    year = ((raw >> 25) & 0x7F) + 1980
    try:
        return int(time.mktime((year, month, day, hour, minute, sec, 0, 0, -1)))
    except Exception:
        return 0


class ExFat:
    """最小 exFAT 只读解析器"""

    def __init__(self, path):
        self.path = path
        self.fd = os.open(path, os.O_RDONLY)
        self.base = 0
        vbr = os.pread(self.fd, 512, 0)
        if len(vbr) < 512:
            raise ValueError("镜像过短: %s" % path)
        if vbr[3:11] != b"EXFAT   ":
            lba = struct.unpack_from("<I", vbr, 446 + 8)[0]
            self.base = lba * 512
            vbr = os.pread(self.fd, 512, self.base)
        if len(vbr) < 512 or vbr[3:11] != b"EXFAT   ":
            raise ValueError("不是 exFAT 卷: %s" % path)
        self.part_offset = struct.unpack_from("<Q", vbr, 64)[0]
        self.vol_len = struct.unpack_from("<Q", vbr, 72)[0]
        self.fat_offset = struct.unpack_from("<I", vbr, 80)[0]
        self.fat_len = struct.unpack_from("<I", vbr, 84)[0]
        self.heap_offset = struct.unpack_from("<I", vbr, 88)[0]
        self.cluster_count = struct.unpack_from("<I", vbr, 92)[0]
        self.root_cluster = struct.unpack_from("<I", vbr, 96)[0]
        self.vol_flags = struct.unpack_from("<H", vbr, 106)[0]
        self.bytes_per_sector = 1 << vbr[108]
        self.cluster_size = self.bytes_per_sector << vbr[109]
        self.num_fats = vbr[110]
        self.active_fat = self.fat_offset
        if self.num_fats > 1 and (self.vol_flags & 0x1):
            self.active_fat += self.fat_len
        self.heap_byte = self.heap_offset * self.bytes_per_sector

    def pread(self, n, off):
        return os.pread(self.fd, n, off + self.base)

    def cluster_off(self, cluster):
        return self.heap_byte + (cluster - 2) * self.cluster_size

    def read_cluster(self, cluster):
        return self.pread(self.cluster_size, self.cluster_off(cluster))

    def fat_next(self, cluster):
        ent = self.pread(4, self.active_fat * self.bytes_per_sector + cluster * 4)
        if len(ent) < 4:
            return 0xFFFFFFFF
        return struct.unpack("<I", ent)[0]

    def chain(self, first, max_clusters=None):
        if first < 2:
            return []
        limit = max_clusters or self.cluster_count
        out = []
        c = first
        while 2 <= c < (self.cluster_count + 2) and len(out) < limit:
            out.append(c)
            nxt = self.fat_next(c)
            if nxt >= 0xFFFFFFF7:
                break
            if nxt < 2 or nxt == c:
                break
            c = nxt
        return out

    def clusters_for(self, entry):
        n = (entry.size + self.cluster_size - 1) // self.cluster_size
        if n <= 0:
            return []
        if entry.no_fat_chain:
            return list(range(entry.cluster, entry.cluster + n))
        return self.chain(entry.cluster, n)

    @staticmethod
    def _set_checksum(buf):
        cs = 0
        for i, b in enumerate(buf):
            if i in (2, 3):
                continue
            cs = ((cs << 15) | (cs >> 1)) & 0xFFFF
            cs = (cs + b) & 0xFFFF
        return cs

    def list_dir(self, cluster, size=0):
        if size > 0:
            clist = self.clusters_for(Entry("", True, cluster, size, size, 0, False, True))
        else:
            clist = self.chain(cluster, 64)
        data = b"".join(self.read_cluster(c) for c in clist)
        entries = []
        i = 0
        total = len(data)
        while i + 32 <= total:
            etype = data[i]
            if etype == 0x00:
                break
            if etype != 0x85:
                i += 32
                continue
            sec_count = data[i + 1]
            set_end = i + 32 * (1 + sec_count)
            if sec_count < 2 or set_end > total:
                break
            raw = data[i:set_end]
            ok = self._set_checksum(raw) == struct.unpack_from("<H", raw, 2)[0]
            attrs = struct.unpack_from("<H", raw, 4)[0]
            mtime = _dos_time(struct.unpack_from("<I", raw, 12)[0])
            name = ""
            first = size_ = vdl = 0
            no_chain = False
            for j in range(sec_count):
                sec = raw[32 * (1 + j):32 * (2 + j)]
                st = sec[0]
                if st == 0xC0:
                    flags = sec[1]
                    vdl = struct.unpack_from("<Q", sec, 8)[0]
                    first = struct.unpack_from("<I", sec, 20)[0]
                    size_ = struct.unpack_from("<Q", sec, 24)[0]
                    no_chain = bool(flags & 0x02)
                elif st == 0xC1:
                    name += sec[2:32].decode("utf-16-le", "ignore")
            name = name.split("\x00")[0]
            if not name or name in (".", ".."):
                i = set_end
                continue
            entries.append(Entry(name, bool(attrs & 0x10), first, size_, vdl, mtime, no_chain, ok))
            i = set_end
        return entries

    @staticmethod
    def find(entries, name):
        low = name.lower()
        for e in entries:
            if e.name.lower() == low:
                return e
        return None

    def close(self):
        try:
            os.close(self.fd)
        except Exception:
            pass


class ImgSource:
    """镜像内文件的只读视图; rel 形如 RecentClips/2026-01-01_00-00-00/xxx.mp4"""

    def __init__(self, img_path, root_name="TeslaCam"):
        self.img_path = img_path
        self.root_name = root_name
        self.ex = ExFat(img_path)
        self._lock = threading.Lock()
        self._dir_cache = {}      # cluster -> (ts, [Entry])
        self._entry_cache = {}    # rel -> (ts, Entry)
        self._clusters_cache = {}  # id(entry) 不可靠, 用 (cluster,size,nochain) -> (ts, [clusters])

    # ---------- 目录 ----------
    def _dir(self, cluster, size=0):
        now = time.time()
        key = (cluster, size)
        hit = self._dir_cache.get(key)
        if hit and now - hit[0] < CACHE_TTL:
            return hit[1]
        try:
            ents = self.ex.list_dir(cluster, size)
        except Exception:
            ents = []
        self._dir_cache[key] = (now, ents)
        if len(self._dir_cache) > 512:
            self._dir_cache.clear()
        return ents

    def teslacam(self):
        root = self._dir(self.ex.root_cluster, 0)
        return ExFat.find(root, self.root_name)

    def entry(self, rel):
        """rel 相对 TeslaCam; 返回 Entry 或 None(带 20 秒缓存)"""
        now = time.time()
        hit = self._entry_cache.get(rel)
        if hit and now - hit[0] < CACHE_TTL:
            return hit[1]
        cur = self.teslacam()
        if not cur:
            return None
        parts = [p for p in rel.replace("\\", "/").split("/") if p]
        for i, part in enumerate(parts):
            if cur is None or not cur.is_dir:
                return None
            ents = self._dir(cur.cluster, cur.size)
            nxt = ExFat.find(ents, part)
            if not nxt:
                return None
            cur = nxt
        self._entry_cache[rel] = (now, cur)
        if len(self._entry_cache) > 4096:
            self._entry_cache.clear()
        return cur

    def stat(self, rel):
        e = self.entry(rel)
        if not e or e.is_dir:
            return None
        return (e.size, e.mtime)

    def exists(self, rel):
        e = self.entry(rel)
        return bool(e and not e.is_dir and e.size > 0)

    def list(self, rel):
        e = self.entry(rel)
        if not e or not e.is_dir:
            return []
        return [x.name for x in self._dir(e.cluster, e.size) if x.valid]

    # ---------- 读 ----------
    def _clusters(self, e):
        key = (e.cluster, e.size, bool(e.no_fat_chain))
        now = time.time()
        hit = self._clusters_cache.get(key)
        if hit and now - hit[0] < CACHE_TTL:
            return hit[1]
        cl = self.ex.clusters_for(e)
        self._clusters_cache[key] = (now, cl)
        if len(self._clusters_cache) > 2048:
            self._clusters_cache.clear()
        return cl

    def iter_range(self, rel, off, length, chunk=65536):
        """按字节区间产出数据块; 越界自动截断。文件不存在产出空。"""
        e = self.entry(rel)
        if not e or e.is_dir:
            return
        size = e.size
        if off >= size or length <= 0:
            return
        off = max(0, int(off))
        end = min(size, off + int(length))
        cs = self.ex.cluster_size
        clusters = self._clusters(e)
        idx = off // cs
        inner = off % cs
        pos = off
        while pos < end and idx < len(clusters):
            cl = clusters[idx]
            data = self.ex.read_cluster(cl)
            if not data:
                break
            piece = data[inner:inner + min(len(data) - inner, end - pos)]
            if not piece:
                break
            # 再切小块, 避免单次写 socket 过大
            for k in range(0, len(piece), chunk):
                yield piece[k:k + chunk]
            pos += len(piece)
            idx += 1
            inner = 0

    def read_all(self, rel, limit=None):
        st = self.stat(rel)
        if not st:
            return b""
        n = st[0] if limit is None else min(st[0], limit)
        return b"".join(self.iter_range(rel, 0, n))

    def close(self):
        self.ex.close()


_shared = {}
_shared_lock = threading.Lock()


def shared(img_path):
    """进程内共享一个只读视图(按路径), 供 HTTP 线程复用"""
    with _shared_lock:
        s = _shared.get(img_path)
        if s is None:
            s = ImgSource(img_path)
            _shared[img_path] = s
        return s


def drop(img_path):
    with _shared_lock:
        s = _shared.pop(img_path, None)
        if s is not None:
            try:
                s.close()
            except Exception:
                pass
