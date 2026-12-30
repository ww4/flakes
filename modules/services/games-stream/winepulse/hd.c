/* Included by winepulse's pulse.c: plays better copies of a game's recorded sounds.
 *
 * KIDS_HD names a folder with pairs <name>.src (the game's own 8-bit mono samples,
 * without a header) and <name>.hd (the same sounds, 44.1 kHz 16-bit at half level,
 * exactly 44100/rate samples for each one in .src). When the game plays 8-bit mono
 * sound, each block is looked up in the .src files, and the matching piece of the .hd
 * file goes to PulseAudio instead. A block that is not found (sounds the game mixed
 * itself, say) is played as it is. Either way it takes exactly the same time. */
#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define HD_RATE 44100
#define HD_WIN 32                     /* bytes compared by hash */
#define HD_FILES 128

struct hd_file { const BYTE *src; const short *hd; UINT32 len; UINT32 ratio; };
struct hd_state { UINT32 ratio; int file; UINT32 pos; float last, prev; UINT64 hits, misses; };

static struct hd_file hd_files[HD_FILES];
static int hd_count = -1;
static UINT32 *hd_table, hd_mask;     /* file << 26 | (offset / HD_WIN) + 1, 0 = empty */
static FILE *hd_log;

static UINT32 hd_hash(const BYTE *p)
{
    UINT64 h = 0, v; int i;
    for (i = 0; i < HD_WIN; i += 8) { memcpy(&v, p + i, 8); h = (h ^ v) * 0x9e3779b97f4a7c15ull; h ^= h >> 29; }
    return h ^ (h >> 32);
}

/* Quiet or constant stretches are everywhere: useless for finding a place. */
static BOOL hd_distinct(const BYTE *p)
{
    int i, lo = 255, hi = 0;
    for (i = 0; i < HD_WIN; i++) { if (p[i] < lo) lo = p[i]; if (p[i] > hi) hi = p[i]; }
    return hi - lo >= 6;
}

static const void *hd_map(const char *path, off_t *size)
{
    struct stat st; void *p; int fd = open(path, O_RDONLY);
    if (fd < 0) return NULL;
    if (fstat(fd, &st) || !st.st_size) { close(fd); return NULL; }
    p = mmap(NULL, st.st_size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    *size = st.st_size;
    return p == MAP_FAILED ? NULL : p;
}

static void hd_load(void)
{
    const char *dir = getenv("KIDS_HD"), *log = getenv("KIDS_HD_LOG");
    char path[1024]; struct dirent *e; DIR *d; UINT64 total = 0; UINT32 i, slot; int f;

    hd_count = 0;
    if (!dir || !(d = opendir(dir))) return;
    if (log) hd_log = fopen(log, "a");
    while ((e = readdir(d)) && hd_count < HD_FILES)
    {
        struct hd_file *h = &hd_files[hd_count]; off_t a, b; size_t n = strlen(e->d_name);
        if (n < 5 || strcmp(e->d_name + n - 4, ".src")) continue;
        snprintf(path, sizeof(path), "%s/%s", dir, e->d_name);
        if (!(h->src = hd_map(path, &a))) continue;
        strcpy(path + strlen(path) - 4, ".hd");
        if (!(h->hd = hd_map(path, &b))) continue;
        if (b % (a * 2) || (b / (a * 2) != 2 && b / (a * 2) != 4) || a >> 30) continue;   /* wrong length */
        h->len = a; h->ratio = b / (a * 2); total += a / HD_WIN; hd_count++;
    }
    closedir(d);
    if (!hd_count) return;
    for (hd_mask = 1024; hd_mask < total * 2; hd_mask *= 2) ;
    if (!(hd_table = calloc(hd_mask--, sizeof(*hd_table)))) { hd_count = 0; return; }
    for (f = 0; f < hd_count; f++)
        for (i = 0; i + HD_WIN <= hd_files[f].len; i += HD_WIN)
        {
            const BYTE *p = hd_files[f].src + i; int tries = 0;
            if (!hd_distinct(p)) continue;
            for (slot = hd_hash(p) & hd_mask; hd_table[slot] && tries < 24; slot = (slot + 1) & hd_mask) tries++;
            if (!hd_table[slot]) hd_table[slot] = (UINT32)f << 25 | (i / HD_WIN + 1);
        }
    if (hd_log) { fprintf(hd_log, "%d files, %llu places\n", hd_count, (unsigned long long)total); fflush(hd_log); }
}

/* Output samples per input sample for this kind of stream, 0 = leave it alone. */
static UINT32 hd_ratio(const pa_sample_spec *ss)
{
    int f;
    if (hd_count < 0) hd_load();
    if (ss->format != PA_SAMPLE_U8 || ss->channels != 1 || HD_RATE % ss->rate) return 0;
    for (f = 0; f < hd_count; f++) if (hd_files[f].ratio == HD_RATE / ss->rate) return hd_files[f].ratio;
    return 0;
}

/* How much of buf[0..n) is at this place in the file. */
static UINT32 hd_same(const struct hd_file *h, UINT32 pos, const BYTE *buf, UINT32 n)
{
    UINT32 i = 0;
    if (pos >= h->len) return 0;
    n = min(n, h->len - pos);
    while (i < n && h->src[pos + i] == buf[i]) i++;
    return i;
}

static BOOL hd_find(struct hd_state *s, const BYTE *buf, UINT32 n)
{
    UINT32 i, slot, best = 0; int tries;
    for (i = 0; i + HD_WIN <= n; i++)
    {
        if (!hd_distinct(buf + i)) continue;
        for (tries = 0, slot = hd_hash(buf + i) & hd_mask; hd_table[slot] && tries < 24; slot = (slot + 1) & hd_mask, tries++)
        {
            int f = hd_table[slot] >> 25; UINT32 at = ((hd_table[slot] & 0x1ffffff) - 1) * HD_WIN, same;
            if (hd_files[f].ratio != s->ratio || at < i || memcmp(hd_files[f].src + at, buf + i, HD_WIN)) continue;
            same = hd_same(&hd_files[f], at - i, buf, n);   /* must hold from the start of the block */
            if (same > best) { best = same; s->file = f; s->pos = at - i; }
        }
        if (best == n) return TRUE;
        if (best) break;
    }
    return best >= HD_WIN;
}

/* n input bytes to n * ratio floats. */
static void hd_convert(struct hd_state *s, const BYTE *buf, UINT32 n, float *out)
{
    float step;
    UINT32 i, j, k;
    UINT64 before = s->hits + s->misses;

    while (n)
    {
        UINT32 same = s->file >= 0 ? hd_same(&hd_files[s->file], s->pos, buf, n) : 0, take;
        BOOL jump = FALSE, hit;
        for (i = 0; i < n && buf[i] == 0x80; i++) ;
        if (same < min(n, HD_WIN) && i < n)
        {
            struct hd_state t = *s;
            if (hd_find(&t, buf, n))
            {
                const struct hd_file *h = &hd_files[t.file];
                size_t from = (size_t)t.pos * h->ratio * 2 & ~(size_t)4095, end = (size_t)h->len * h->ratio * 2;
                *s = t; same = hd_same(h, s->pos, buf, n); jump = TRUE;
                /* read the next few seconds from the disk before they are needed */
                madvise((char *)h->hd + from, min((size_t)1 << 20, end - from), MADV_WILLNEED);
            }
            else if (!same) { jump = s->file >= 0; s->file = -1; }
        }
        hit = same > 0;
        if (hit) take = same;
        else
        {
            /* Not one of ours, or silence between clips: up to where one may start. */
            take = i ? i : n;
            if (!i) for (j = 1; j + HD_WIN <= n; j++)
            {
                struct hd_state t = *s;
                if (buf[j - 1] == 0x80 && buf[j] != 0x80 && hd_find(&t, buf + j, n - j)) { take = j; break; }
            }
        }
        step = 0;
        for (i = 0; i < take; i++)
        {
            float v = (buf[i] - 128) / 128.0f;
            for (k = 0; k < s->ratio; k++)
            {
                float y = hit ? hd_files[s->file].hd[(size_t)(s->pos + i) * s->ratio + k] / 16384.0f
                              : s->prev + (v - s->prev) * (k + 1) / s->ratio;
                if (!i && !k && jump) step = s->last - y;    /* no click where the two meet */
                *out++ = y + step;
                s->last = y + step;
                step *= 0.985f;
            }
            s->prev = v;
        }
        if (hit) { s->pos += take; s->hits += take; } else s->misses += take;
        buf += take; n -= take;
    }
    /* Some games keep one stream open all the time: a line every 10 seconds. */
    if (hd_log && before / 220500 != (s->hits + s->misses) / 220500)
    {
        fprintf(hd_log, "stream %p: %llu samples swapped, %llu as they were so far\n", (void *)s,
                (unsigned long long)s->hits, (unsigned long long)s->misses);
        fflush(hd_log);
    }
}
