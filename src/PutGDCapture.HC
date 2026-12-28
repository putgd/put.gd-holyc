// PutGDCapture.HC - Ring-0 screen and interactive region capture from gr.dc2

#ifndef PUTGD_CAPTURE_HC
#define PUTGD_CAPTURE_HC

static Bool putgd_sel_active = FALSE;
static Bool putgd_sel_dragging = FALSE;
static I64 putgd_sel_x1 = 0;
static I64 putgd_sel_y1 = 0;
static I64 putgd_sel_x2 = 0;
static I64 putgd_sel_y2 = 0;
static U0 (*putgd_prev_final_update)(CDC *dc) = NULL;

static U0 PutGDRegionOverlayCB(CDC *dc)
{
  I64 rx1, ry1, rx2, ry2, mx, my;
  if (putgd_prev_final_update)
    (*putgd_prev_final_update)(dc);
  if (!putgd_sel_active)
    return;

  mx = ClampI64(ms.pos.x, 0, GR_WIDTH - 1);
  my = ClampI64(ms.pos.y, 0, GR_HEIGHT - 1);

  if (putgd_sel_dragging) {
    rx1 = MinI64(putgd_sel_x1, putgd_sel_x2);
    ry1 = MinI64(putgd_sel_y1, putgd_sel_y2);
    rx2 = MaxI64(putgd_sel_x1, putgd_sel_x2);
    ry2 = MaxI64(putgd_sel_y1, putgd_sel_y2);

    dc->color = BLACK;
    GrBorder(dc, rx1 - 1, ry1 - 1, rx2 + 1, ry2 + 1);
    dc->color = YELLOW;
    GrBorder(dc, rx1, ry1, rx2, ry2);
    dc->color = WHITE;
    GrPrint(dc, ClampI64(rx1 + 4, 2, GR_WIDTH - 140),
            ClampI64(ry1 - 12, 2, GR_HEIGHT - 12),
            "%dx%d", rx2 - rx1 + 1, ry2 - ry1 + 1);
  } else {
    dc->color = YELLOW;
    GrLine(dc, mx, 0, mx, GR_HEIGHT - 1);
    GrLine(dc, 0, my, GR_WIDTH - 1, my);
    dc->color = BLACK;
    GrRect(dc, 8, 8, 300, 14);
    dc->color = YELLOW;
    GrPrint(dc, 12, 11, "put.gd: Drag region (Esc to cancel)");
  }
}

// Captures the full 640x480 16-color desktop directly from Ring-0 gr.dc2.
CDC *PutGDCaptureScreen()
{
  CDC *dc, *fb;
  I64 y, x, w, h;
  U8 *src, *dst;

  Refresh(0, FALSE);
  w = GR_WIDTH;
  h = GR_HEIGHT;
  dc = DCNew(w, h);
  if (!dc)
    return NULL;

  GrPaletteGet(dc->palette);

  if (gr.dc2 && gr.dc2->body) {
    for (y = 0; y < h; y++) {
      src = gr.dc2->body + y * gr.dc2->width_internal;
      dst = dc->body + y * dc->width_internal;
      for (x = 0; x < w; x++)
        dst[x] = (src[x] & 0x0F);
    }
  } else {
    fb = DCScrnCapture(FALSE);
    if (fb) {
      for (y = 0; y < h; y++) {
        src = fb->body + y * fb->width_internal;
        dst = dc->body + y * dc->width_internal;
        for (x = 0; x < w; x++)
          dst[x] = (src[x] & 0x0F);
      }
      DCDel(fb);
    }
  }
  return dc;
}

// Extracts an inclusive rectangle [x1..x2, y1..y2] from an existing CDC.
CDC *PutGDCropDC(CDC *src, I64 x1, I64 y1, I64 x2, I64 y2)
{
  I64 lx, ly, rx, ry, w, h, y;
  CDC *dst;

  if (!src || !src->body)
    return NULL;

  lx = ClampI64(MinI64(x1, x2), 0, src->width - 1);
  rx = ClampI64(MaxI64(x1, x2), 0, src->width - 1);
  ly = ClampI64(MinI64(y1, y2), 0, src->height - 1);
  ry = ClampI64(MaxI64(y1, y2), 0, src->height - 1);

  w = rx - lx + 1;
  h = ry - ly + 1;
  if (w <= 0 || h <= 0)
    return NULL;

  dst = DCNew(w, h);
  if (!dst)
    return NULL;

  MemCpy(dst->palette, src->palette, sizeof(CBGR48) * COLORS_NUM);
  for (y = 0; y < h; y++)
    MemCpy(dst->body + y * dst->width_internal,
           src->body + (ly + y) * src->width_internal + lx, w);

  return dst;
}

CDC *PutGDCaptureRegion(I64 x1, I64 y1, I64 x2, I64 y2)
{
  CDC *full = PutGDCaptureScreen();
  CDC *crop;
  if (!full)
    return NULL;
  crop = PutGDCropDC(full, x1, y1, x2, y2);
  DCDel(full);
  return crop;
}

// Interactive mouse-drag region selector. Returns NULL if cancelled with Esc.
CDC *PutGDCaptureRegionInteractive(I64 *out_x = NULL, I64 *out_y = NULL)
{
  I64 key, sc;
  Bool cancelled = FALSE;
  Bool done = FALSE;
  I64 rx1, ry1, rx2, ry2;

  putgd_sel_active = TRUE;
  putgd_sel_dragging = FALSE;
  putgd_prev_final_update = gr.fp_final_scrn_update;
  gr.fp_final_scrn_update = &PutGDRegionOverlayCB;

  // Wait for any already-held mouse button to release
  while (ms.lb)
    Sleep(10);

  while (!done && !cancelled) {
    if (ScanKey(&key, &sc)) {
      if (key == CH_ESC || key == CH_SHIFT_ESC) {
        cancelled = TRUE;
        break;
      }
    }
    if (!putgd_sel_dragging) {
      if (ms.lb) {
        putgd_sel_dragging = TRUE;
        putgd_sel_x1 = ClampI64(ms.pos.x, 0, GR_WIDTH - 1);
        putgd_sel_y1 = ClampI64(ms.pos.y, 0, GR_HEIGHT - 1);
        putgd_sel_x2 = putgd_sel_x1;
        putgd_sel_y2 = putgd_sel_y1;
      }
    } else {
      putgd_sel_x2 = ClampI64(ms.pos.x, 0, GR_WIDTH - 1);
      putgd_sel_y2 = ClampI64(ms.pos.y, 0, GR_HEIGHT - 1);
      if (!ms.lb)
        done = TRUE;
    }
    Sleep(15);
  }

  putgd_sel_active = FALSE;
  putgd_sel_dragging = FALSE;
  gr.fp_final_scrn_update = putgd_prev_final_update;
  putgd_prev_final_update = NULL;

  // Refresh twice so the selection border is completely cleared before capture
  Refresh(0, FALSE);
  Sleep(40);
  Refresh(0, FALSE);

  if (cancelled)
    return NULL;

  rx1 = MinI64(putgd_sel_x1, putgd_sel_x2);
  ry1 = MinI64(putgd_sel_y1, putgd_sel_y2);
  rx2 = MaxI64(putgd_sel_x1, putgd_sel_x2);
  ry2 = MaxI64(putgd_sel_y1, putgd_sel_y2);

  if ((rx2 - rx1) < 4 || (ry2 - ry1) < 4)
    return NULL;

  if (out_x) *out_x = rx1;
  if (out_y) *out_y = ry1;
  return PutGDCaptureRegion(rx1, ry1, rx2, ry2);
}

#endif
