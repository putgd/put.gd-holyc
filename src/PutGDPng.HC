// PutGDPng.HC - Pure HolyC 4-bit indexed PNG encoder for Shrine / TempleOS
// Encodes a 16-color CDC (using the active VGA palette or dc->palette) into
// a standards-compliant PNG (IHDR + PLTE + zlib stored-DEFLATE IDAT + IEND).

#ifndef PUTGD_PNG_HC
#define PUTGD_PNG_HC

#define PUTGD_ZLIB_BLOCK_MAX 32768

static U32 putgd_crc32_tbl[256];
static Bool putgd_crc32_ready = FALSE;

U0 PutGDCrc32Init()
{
  I64 n, k;
  U32 c;
  if (putgd_crc32_ready)
    return;
  for (n = 0; n < 256; n++) {
    c = n(U32);
    for (k = 0; k < 8; k++) {
      if (c & 1)
        c = 0xEDB88320 ^ (c >> 1);
      else
        c = c >> 1;
    }
    putgd_crc32_tbl[n] = c;
  }
  putgd_crc32_ready = TRUE;
}

U32 PutGDCrc32(U8 *buf, I64 len)
{
  U32 c = 0xFFFFFFFF;
  I64 i;
  PutGDCrc32Init();
  for (i = 0; i < len; i++)
    c = putgd_crc32_tbl[(c ^ buf[i]) & 0xFF] ^ (c >> 8);
  return c ^ 0xFFFFFFFF;
}

U0 PutGDWriteBE32(U8 *p, U32 v)
{
  p[0] = ((v >> 24) & 0xFF);
  p[1] = ((v >> 16) & 0xFF);
  p[2] = ((v >> 8) & 0xFF);
  p[3] = (v & 0xFF);
}

U0 PutGDWriteLE16(U8 *p, U16 v)
{
  p[0] = (v & 0xFF);
  p[1] = ((v >> 8) & 0xFF);
}

I64 PutGDWriteChunk(U8 *dst, U8 *ctype, U8 *payload, I64 plen)
{
  U32 crc;
  PutGDWriteBE32(dst, plen(U32));
  MemCpy(dst + 4, ctype, 4);
  if (plen > 0 && payload)
    MemCpy(dst + 8, payload, plen);
  crc = PutGDCrc32(dst + 4, 4 + plen);
  PutGDWriteBE32(dst + 8 + plen, crc);
  return 12 + plen;
}

// Encodes dc (8-bit-per-pixel indexed 0..15) into a 4-bit indexed PNG buffer.
// Caller must Free(*out_buf). Returns TRUE on success.
Bool PutGDEncodePng(CDC *dc, U8 **out_buf, I64 *out_len)
{
  I64 w, h, row_bytes, raw_len, num_blocks, zlib_len, total_len;
  I64 y, x, pos, remain, blk_len;
  U8 *raw_buf, *png_buf, *p, *src_row, *idat_type_start, *z;
  U8 ihdr[13];
  U8 plte[COLORS_NUM * 3];
  CBGR48 pal[COLORS_NUM];
  U32 s1 = 1, s2 = 0, adler;
  U8 hi, lo;
  I64 i;
  Bool has_pal = FALSE;

  if (!dc || !dc->body || dc->width <= 0 || dc->height <= 0)
    return FALSE;

  w = dc->width;
  h = dc->height;
  row_bytes = (w + 1) >> 1;
  raw_len = h * (1 + row_bytes);

  raw_buf = MAlloc(raw_len);
  if (!raw_buf)
    return FALSE;

  // Build uncompressed PNG scanlines (filter type 0 + 4-bit packed pixels)
  // and compute Adler-32 over the exact uncompressed stream.
  pos = 0;
  for (y = 0; y < h; y++) {
    raw_buf[pos] = 0; // PNG filter type 0 (None)
    s1 = (s1 + 0) % 65521;
    s2 = (s2 + s1) % 65521;
    pos++;

    src_row = dc->body + y * dc->width_internal;
    for (x = 0; x < w; x += 2) {
      hi = (src_row[x] & 0x0F);
      if (x + 1 < w)
        lo = (src_row[x + 1] & 0x0F);
      else
        lo = 0;
      raw_buf[pos] = ((hi << 4) | lo);
      s1 = (s1 + raw_buf[pos]) % 65521;
      s2 = (s2 + s1) % 65521;
      pos++;
    }
  }
  adler = ((s2 << 16) | s1);

  // Use dc->palette if populated, else query active VGA hardware palette.
  for (i = 0; i < COLORS_NUM; i++) {
    if (dc->palette[i].r || dc->palette[i].g || dc->palette[i].b) {
      has_pal = TRUE;
      break;
    }
  }
  if (has_pal)
    MemCpy(pal, dc->palette, sizeof(CBGR48) * COLORS_NUM);
  else
    GrPaletteGet(pal);

  for (i = 0; i < COLORS_NUM; i++) {
    plte[i * 3 + 0] = ((pal[i].r >> 8) & 0xFF);
    plte[i * 3 + 1] = ((pal[i].g >> 8) & 0xFF);
    plte[i * 3 + 2] = ((pal[i].b >> 8) & 0xFF);
  }

  num_blocks = (raw_len + PUTGD_ZLIB_BLOCK_MAX - 1) / PUTGD_ZLIB_BLOCK_MAX;
  if (num_blocks < 1)
    num_blocks = 1;
  zlib_len = 2 + num_blocks * 5 + raw_len + 4;

  // 8 (sig) + 25 (IHDR) + 60 (PLTE) + (12 + zlib_len) (IDAT) + 12 (IEND)
  total_len = 8 + (12 + 13) + (12 + COLORS_NUM * 3) + (12 + zlib_len) + 12;
  png_buf = MAlloc(total_len);
  if (!png_buf) {
    Free(raw_buf);
    return FALSE;
  }

  p = png_buf;
  // PNG 8-byte signature
  p[0] = 0x89; p[1] = 0x50; p[2] = 0x4E; p[3] = 0x47;
  p[4] = 0x0D; p[5] = 0x0A; p[6] = 0x1A; p[7] = 0x0A;
  p += 8;

  // IHDR: 4-bit indexed color (color_type = 3)
  PutGDWriteBE32(ihdr + 0, w(U32));
  PutGDWriteBE32(ihdr + 4, h(U32));
  ihdr[8]  = 4; // bit depth = 4
  ihdr[9]  = 3; // color type = indexed palette
  ihdr[10] = 0; // compression = deflate
  ihdr[11] = 0; // filter = standard
  ihdr[12] = 0; // interlace = none
  p += PutGDWriteChunk(p, "IHDR", ihdr, 13);

  // PLTE: 16 VGA RGB entries
  p += PutGDWriteChunk(p, "PLTE", plte, COLORS_NUM * 3);

  // IDAT chunk header (payload written directly into png_buf to avoid extra copy)
  PutGDWriteBE32(p, zlib_len(U32));
  p[4] = 'I'; p[5] = 'D'; p[6] = 'A'; p[7] = 'T';
  idat_type_start = p + 4;
  z = p + 8;

  // Zlib header: CMF=0x78 (deflate, 32K), FLG=0x01 (FCHECK valid, no dict)
  *z++ = 0x78;
  *z++ = 0x01;

  pos = 0;
  remain = raw_len;
  while (remain > 0) {
    blk_len = remain;
    if (blk_len > PUTGD_ZLIB_BLOCK_MAX)
      blk_len = PUTGD_ZLIB_BLOCK_MAX;
    if (remain == blk_len)
      *z++ = 0x01; // BFINAL=1, BTYPE=00 (stored)
    else
      *z++ = 0x00; // BFINAL=0, BTYPE=00 (stored)
    PutGDWriteLE16(z, blk_len(U16));
    z += 2;
    PutGDWriteLE16(z, ((~blk_len) & 0xFFFF)(U16));
    z += 2;
    MemCpy(z, raw_buf + pos, blk_len);
    z += blk_len;
    pos += blk_len;
    remain -= blk_len;
  }

  // Zlib Adler-32 trailer (big-endian)
  PutGDWriteBE32(z, adler);
  z += 4;

  // IDAT CRC-32
  PutGDWriteBE32(z, PutGDCrc32(idat_type_start, 4 + zlib_len));
  p = z + 4;

  // IEND chunk
  p += PutGDWriteChunk(p, "IEND", NULL, 0);

  Free(raw_buf);
  *out_buf = png_buf;
  *out_len = total_len;
  return TRUE;
}

Bool PutGDSavePngFile(CDC *dc, U8 *filename)
{
  U8 *buf = NULL;
  I64 len = 0;
  if (!PutGDEncodePng(dc, &buf, &len))
    return FALSE;
  FileWrite(filename, buf, len);
  Free(buf);
  return TRUE;
}

#endif
