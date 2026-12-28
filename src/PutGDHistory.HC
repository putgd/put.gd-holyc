// PutGDHistory.HC - Native DolDoc History (~/PutGD/History.DD) with inline 16-color sprites

#ifndef PUTGD_HISTORY_HC
#define PUTGD_HISTORY_HC

#define PUTGD_DIR_HOME "~/PutGD"
#define PUTGD_DIR_RAM  "B:/PutGD"

static I64 putgd_shot_seq = 0;

U8 *PutGDDir()
{
  if (DrvIsWritable('~'))
    return PUTGD_DIR_HOME;
  return PUTGD_DIR_RAM;
}

U0 PutGDHistoryPath(U8 *out_path, I64 out_sz)
{
  no_warn out_sz;
  StrPrint(out_path, "%s/History.DD", PutGDDir());
}

U0 PutGDEnsureDir()
{
  U8 *dir = PutGDDir();
  if (!FileFind(dir))
    DirMk(dir);
}

// Nearest-neighbor downscale to a crisp 16-color thumbnail CDC for DolDoc sprites.
CDC *PutGDMakeThumb(CDC *src, I64 max_w = 160, I64 max_h = 120)
{
  I64 tw, th, x, y, sx, sy;
  CDC *thumb;
  U8 *srow, *drow;

  if (!src || !src->body || src->width <= 0 || src->height <= 0)
    return NULL;

  tw = src->width;
  th = src->height;
  if (tw > max_w) {
    th = th * max_w / tw;
    tw = max_w;
  }
  if (th > max_h) {
    tw = tw * max_h / th;
    th = max_h;
  }
  if (tw < 8) tw = 8;
  if (th < 8) th = 8;

  thumb = DCNew(tw, th);
  if (!thumb)
    return NULL;

  MemCpy(thumb->palette, src->palette, sizeof(CBGR48) * COLORS_NUM);

  for (y = 0; y < th; y++) {
    sy = y * src->height / th;
    srow = src->body + sy * src->width_internal;
    drow = thumb->body + y * thumb->width_internal;
    for (x = 0; x < tw; x++) {
      sx = x * src->width / tw;
      drow[x] = (srow[sx] & 0x0F);
    }
  }
  return thumb;
}

// Appends a capture entry with timestamp, redaction count, URL, Copy button,
// and an inline 16-color sprite to ~/PutGD/History.DD.
U0 PutGDRecordHistory(CDC *dc, U8 *png_path, U8 *url, I64 redact_cnt)
{
  CDoc *hdoc;
  CDateStruct ds;
  CDC *thumb;
  CSprite *sp;
  U8 hfile[128];
  U8 esc_url[600];

  PutGDEnsureDir();
  PutGDHistoryPath(hfile, sizeof(hfile));

  if (FileFind(hfile)) {
    hdoc = DocRead(hfile);
  } else {
    hdoc = DocNew(hfile);
    DocPrint(hdoc, "%cFG,5%c=== put.gd Capture History (Shrine / HolyC) ===%cFG%c\n\n",
             PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR);
  }

  DocBottom(hdoc);
  Date2Struct(&ds, Now);

  DocPrint(hdoc, "%cFG,3%c------------------------------------------------------------%cFG%c\n",
           PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR);
  DocPrint(hdoc, "%cFG,2%c[%04d-%02d-%02d %02d:%02d:%02d]%cFG%c  %dx%d  |  Quick Redact: %d\n",
           PUTGD_DLR, PUTGD_DLR,
           ds.year, ds.mon, ds.day_of_mon, ds.hour, ds.min, ds.sec,
           PUTGD_DLR, PUTGD_DLR,
           dc->width, dc->height, redact_cnt);

  if (png_path && png_path[0]) {
    DocPrint(hdoc, "File : ");
    PutGDDocPrintLiteral(hdoc, png_path);
    DocPrint(hdoc, "\n");
  }

  if (url && url[0] && PutGDValidateUrl(url)) {
    DocPrint(hdoc, "Link : %cFG,1%c", PUTGD_DLR, PUTGD_DLR);
    PutGDDocPrintLiteral(hdoc, url);
    DocPrint(hdoc, "%cFG%c  ", PUTGD_DLR, PUTGD_DLR);
    if (PutGDEscapeMacroStr(esc_url, sizeof(esc_url), url)) {
      DocPrint(hdoc, "%cBT,\"Copy URL\",LM=\"PutGDCopyToClip(\\\"%s\\\");\\n\"%c\n",
               PUTGD_DLR, esc_url, PUTGD_DLR);
    } else {
      DocPrint(hdoc, "\n");
    }
  } else {
    DocPrint(hdoc, "Link : (local only)\n");
  }

  thumb = PutGDMakeThumb(dc, 160, 120);
  if (thumb) {
    sp = DC2Sprite(thumb);
    if (sp) {
      DocPrint(hdoc, "\n");
      DocSprite(hdoc, sp);
      DocPrint(hdoc, "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n");
      Free(sp);
    }
    DCDel(thumb);
  }

  DocWrite(hdoc);
  DocDel(hdoc);
}

// Opens ~/PutGD/History.DD in the native TempleOS/Shrine DolDoc viewer/editor.
U0 PutGDOpenHistory()
{
  U8 hfile[128];
  CDoc *hdoc;
  PutGDEnsureDir();
  PutGDHistoryPath(hfile, sizeof(hfile));
  if (!FileFind(hfile)) {
    hdoc = DocNew(hfile);
    DocPrint(hdoc, "%cFG,5%c=== put.gd Capture History (Shrine / HolyC) ===%cFG%c\n\n",
             PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR);
    DocPrint(hdoc, "No captures recorded yet.\n");
    DocWrite(hdoc);
    DocDel(hdoc);
  }
  Ed(hfile);
}

// Generates next unused sequential local PNG filename under ~/PutGD/ (or B:/PutGD/),
// skipping any files already present from earlier sessions.
// Returns FALSE if no unused slot exists up to 99999 (never overwrites existing files).
Bool PutGDNextShotPath(U8 *out_path, I64 out_sz)
{
  I64 seq;
  if (!out_path || out_sz < 32)
    return FALSE;
  PutGDEnsureDir();
  seq = putgd_shot_seq;
  while (seq < 99999) {
    seq++;
    StrPrint(out_path, "%s/shot_%04d.png", PutGDDir(), seq);
    if (!FileFind(out_path)) {
      putgd_shot_seq = seq;
      return TRUE;
    }
  }
  out_path[0] = 0;
  return FALSE;
}

#endif
