// PutGDRedact.HC - Ring-0 DolDoc (CDoc) Quick Redact + manual rectangle redaction
// Walks live Core0 task DolDoc buffers, detects emails and secret tokens,
// resolves exact on-screen glyph cells (respecting window clipping and Z-order),
// and blacks out the matching pixel boxes on the captured CDC.

#ifndef PUTGD_REDACT_HC
#define PUTGD_REDACT_HC

#define PUTGD_MAX_REDACT_BOXES 128
#define PUTGD_CELL_MASK_LEN    (TEXT_ROWS * TEXT_COLS)

class CPutGDRect {
  I64 x, y, w, h;
};

static CPutGDRect putgd_last_boxes[PUTGD_MAX_REDACT_BOXES];
static I64 putgd_last_box_cnt = 0;

static Bool PutGDIsAlpha(U8 ch)
{
  return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z');
}

static Bool PutGDIsDigit(U8 ch)
{
  return (ch >= '0' && ch <= '9');
}

static Bool PutGDIsAlnum(U8 ch)
{
  return PutGDIsAlpha(ch) || PutGDIsDigit(ch);
}

static Bool PutGDIsEmailLocal(U8 ch)
{
  return PutGDIsAlnum(ch) || ch == '.' || ch == '_' ||
         ch == '%' || ch == '+' || ch == '-';
}

static Bool PutGDIsEmailDomain(U8 ch)
{
  return PutGDIsAlnum(ch) || ch == '.' || ch == '-';
}

static Bool PutGDIsTokenChar(U8 ch)
{
  return PutGDIsAlnum(ch) || ch == '_' || ch == '-' || ch == '.';
}

static U8 PutGDToLower(U8 ch)
{
  if (ch >= 'A' && ch <= 'Z')
    return ch + ('a' - 'A');
  return ch;
}

static Bool PutGDStartsWithCI(U8 *s, U8 *prefix)
{
  I64 i = 0;
  while (prefix[i]) {
    if (!s[i] || PutGDToLower(s[i]) != PutGDToLower(prefix[i]))
      return FALSE;
    i++;
  }
  return TRUE;
}

static Bool PutGDStartsWith(U8 *s, U8 *prefix)
{
  I64 i = 0;
  while (prefix[i]) {
    if (s[i] != prefix[i])
      return FALSE;
    i++;
  }
  return TRUE;
}

// Solidly fills [x..x+w-1, y..y+h-1] on dc with fill_color (default BLACK).
U0 PutGDRedactRect(CDC *dc, I64 x, I64 y, I64 w, I64 h, U8 fill_color = BLACK)
{
  I64 x0, y0, x1, y1, row, col;
  U8 *dst;

  if (!dc || !dc->body || w <= 0 || h <= 0)
    return;

  x0 = ClampI64(x, 0, dc->width);
  y0 = ClampI64(y, 0, dc->height);
  x1 = ClampI64(x + w, 0, dc->width);
  y1 = ClampI64(y + h, 0, dc->height);

  if (x1 <= x0 || y1 <= y0)
    return;

  for (row = y0; row < y1; row++) {
    dst = dc->body + row * dc->width_internal;
    for (col = x0; col < x1; col++)
      dst[col] = (fill_color & 0x0F);
  }

  if (putgd_last_box_cnt < PUTGD_MAX_REDACT_BOXES) {
    putgd_last_boxes[putgd_last_box_cnt].x = x0;
    putgd_last_boxes[putgd_last_box_cnt].y = y0;
    putgd_last_boxes[putgd_last_box_cnt].w = x1 - x0;
    putgd_last_boxes[putgd_last_box_cnt].h = y1 - y0;
    putgd_last_box_cnt++;
  }
}

// Marks visible glyph cells for a matched character span [col_start..col_end)
// on screen row scr_row in cell_mask, checking window bounds and gr.win_z_buf.
// Uses a full-screen cell mask (TEXT_ROWS * TEXT_COLS) so no detected secret
// cell can ever be dropped regardless of how many matches appear on screen.
static I64 PutGDMarkVisibleCells(U8 *cell_mask, I64 mask_len,
    CTask *task, I64 scr_row, I64 col_start, I64 col_end)
{
  I64 c, marked = 0, idx;
  Bool vis;

  if (!cell_mask || mask_len < (TEXT_ROWS * TEXT_COLS))
    return 0;
  if (scr_row < task->win_top || scr_row > task->win_bottom)
    return 0;
  if (scr_row < 0 || scr_row >= TEXT_ROWS)
    return 0;

  if (col_start < task->win_left)
    col_start = task->win_left;
  if (col_end > task->win_right + 1)
    col_end = task->win_right + 1;
  if (col_start < 0)
    col_start = 0;
  if (col_end > TEXT_COLS)
    col_end = TEXT_COLS;
  if (col_end <= col_start)
    return 0;

  for (c = col_start; c < col_end; c++) {
    vis = FALSE;
    if (!gr.win_z_buf)
      vis = TRUE;
    else if (gr.win_z_buf[scr_row * TEXT_COLS + c] == task->win_z_num)
      vis = TRUE;

    if (vis) {
      idx = scr_row * TEXT_COLS + c;
      if (idx >= 0 && idx < mask_len) {
        cell_mask[idx] = 1;
        marked++;
      }
    }
  }
  return marked;
}

// Scans a single string for email addresses and secret tokens, marking
// every visible glyph cell in cell_mask. Returns number of sensitive spans.
static I64 PutGDScanLineToMask(U8 *cell_mask, I64 mask_len,
    CTask *task, U8 *s, I64 base_col, I64 scr_row)
{
  I64 len = StrLen(s);
  I64 i = 0, hits = 0;
  I64 l, r, k, v, last_dot, pref_len, kv_len, quote_ch;
  Bool tld_ok, matched;

  while (i < len) {
    matched = FALSE;

    // 1. Check for email address centered at '@'
    if (s[i] == '@' && i > 0 && i + 3 < len) {
      l = i - 1;
      r = i + 1;
      while (l >= 0 && PutGDIsEmailLocal(s[l]))
        l--;
      l++;
      while (r < len && PutGDIsEmailDomain(s[r]))
        r++;
      while (r > i + 1 && (s[r - 1] == '.' || s[r - 1] == '-'))
        r--;
      last_dot = -1;
      for (k = i + 1; k < r; k++) {
        if (s[k] == '.')
          last_dot = k;
      }
      tld_ok = FALSE;
      if (last_dot > i + 1 && (r - last_dot - 1) >= 2) {
        tld_ok = TRUE;
        for (k = last_dot + 1; k < r; k++) {
          if (!PutGDIsAlpha(s[k])) {
            tld_ok = FALSE;
            break;
          }
        }
      }
      if (l < i && tld_ok && s[i + 1] != '.' && s[i + 1] != '-') {
        if (PutGDMarkVisibleCells(cell_mask, mask_len, task, scr_row,
              base_col + l, base_col + r) > 0)
          hits++;
        i = r;
        matched = TRUE;
      }
    }

    // 2. Check for known secret token prefixes at token boundaries
    if (!matched && (i == 0 || !PutGDIsAlnum(s[i - 1]))) {
      pref_len = 0;
      if (PutGDStartsWith(s + i, "github_pat_")) pref_len = 11;
      else if (PutGDStartsWith(s + i, "sk_live_")) pref_len = 8;
      else if (PutGDStartsWith(s + i, "sk_test_")) pref_len = 8;
      else if (PutGDStartsWith(s + i, "xoxb-")) pref_len = 5;
      else if (PutGDStartsWith(s + i, "xoxp-")) pref_len = 5;
      else if (PutGDStartsWith(s + i, "ghp_")) pref_len = 4;
      else if (PutGDStartsWith(s + i, "gho_")) pref_len = 4;
      else if (PutGDStartsWith(s + i, "AKIA")) pref_len = 4;
      else if (PutGDStartsWith(s + i, "ASIA")) pref_len = 4;
      else if (PutGDStartsWith(s + i, "AIza")) pref_len = 4;
      else if (PutGDStartsWith(s + i, "sk-")) pref_len = 3;

      if (pref_len > 0) {
        r = i + pref_len;
        while (r < len && PutGDIsTokenChar(s[r]))
          r++;
        if ((r - (i + pref_len)) >= 8) {
          if (PutGDMarkVisibleCells(cell_mask, mask_len, task, scr_row,
                base_col + i, base_col + r) > 0)
            hits++;
          i = r;
          matched = TRUE;
        }
      }

      // 3. Bearer <token>
      if (!matched && PutGDStartsWithCI(s + i, "bearer ")) {
        v = i + 7;
        while (v < len && s[v] == ' ')
          v++;
        r = v;
        while (r < len && PutGDIsTokenChar(s[r]))
          r++;
        if ((r - v) >= 8) {
          if (PutGDMarkVisibleCells(cell_mask, mask_len, task, scr_row,
                base_col + v, base_col + r) > 0)
            hits++;
          i = r;
          matched = TRUE;
        }
      }

      // 4. Key-value secrets: token=, secret=, api_key=, apikey=, password=
      // Supports unquoted (token=abc123) and quoted (password="abc123", token='abc123') values.
      if (!matched) {
        kv_len = 0;
        if (PutGDStartsWithCI(s + i, "password=")) kv_len = 9;
        else if (PutGDStartsWithCI(s + i, "api_key=")) kv_len = 8;
        else if (PutGDStartsWithCI(s + i, "apikey=")) kv_len = 7;
        else if (PutGDStartsWithCI(s + i, "secret=")) kv_len = 7;
        else if (PutGDStartsWithCI(s + i, "token=")) kv_len = 6;

        if (kv_len > 0) {
          v = i + kv_len;
          quote_ch = 0;
          if (v < len && (s[v] == '"' || s[v] == '\'')) {
            quote_ch = s[v];
            v++;
            r = v;
            while (r < len && s[r] != quote_ch) {
              if (s[r] == '\\' && r + 1 < len && (s[r + 1] == quote_ch || s[r + 1] == '\\'))
                r += 2;
              else
                r++;
            }
          } else {
            r = v;
            while (r < len && s[r] > ' ' && s[r] != '"' && s[r] != '\'' &&
                   s[r] != ',' && s[r] != ';' && s[r] != '\\')
              r++;
          }
          if ((r - v) >= 4) {
            if (PutGDMarkVisibleCells(cell_mask, mask_len, task, scr_row,
                  base_col + v, base_col + r) > 0)
              hits++;
            i = r;
            if (quote_ch && i < len && s[i] == quote_ch)
              i++;
            matched = TRUE;
          }
        }
      }
    }

    if (!matched)
      i++;
  }

  return hits;
}

// Ring-0 DolDoc (CDoc) scanner: walks every visible Core0 task's live CDoc
// entries and marks every detected sensitive screen cell in cell_mask
// (TEXT_ROWS * TEXT_COLS bytes). Returns the number of sensitive spans detected.
I64 PutGDScanQuickRedactMask(U8 *cell_mask, I64 mask_len)
{
  CTask *task, *start_task;
  CDoc *doc;
  CDocEntry *e;
  Bool unlock;
  I64 guard = 0, total_hits = 0;
  I64 scr_row, base_col;

  if (!cell_mask || mask_len < (TEXT_ROWS * TEXT_COLS))
    return 0;

  MemSet(cell_mask, 0, TEXT_ROWS * TEXT_COLS);

  start_task = task = sys_winmgr_task;
  if (!task)
    return 0;

  do {
    if (!TaskValidate(task) || guard++ > 256)
      break;

    if (task != sys_winmgr_task &&
        Bt(&task->display_flags, DISPLAYf_SHOW) &&
        !(task->win_inhibit & WIF_SELF_DOC)) {
      doc = DocPut(task);
      if (doc && doc->doc_signature == DOC_SIGNATURE_VAL) {
        unlock = DocLock(doc);
        e = doc->head.next;
        while (e != doc) {
          if ((e->de_flags & DOCEF_TAG) && e->tag && e->tag[0] &&
              !(e->de_flags & DOCEF_DONT_DRAW)) {
            scr_row = task->win_top + (task->scroll_y >> 3) +
                      (e->y - doc->top_line_num);
            base_col = task->win_left + (task->scroll_x >> 3) +
                       (e->x - doc->line_start_col);
            total_hits += PutGDScanLineToMask(cell_mask, mask_len,
                            task, e->tag, base_col, scr_row);
          }
          e = e->next;
        }
        if (unlock)
          DocUnlock(doc);
      }
    }

    task = task->next_task;
  } while (task && task != start_task);

  return total_hits;
}

// Applies a full-screen redaction cell mask onto dc (adjusted by crop_x, crop_y).
// Every marked cell is painted unconditionally; returns the number of painted runs.
I64 PutGDApplyRedactMask(CDC *dc, U8 *cell_mask, I64 mask_len,
    I64 crop_x = 0, I64 crop_y = 0)
{
  I64 r, c, run_start, painted = 0;
  I64 px, py, pw, ph, x0, y0, x1, y1;

  if (!dc || !dc->body || !cell_mask || mask_len < (TEXT_ROWS * TEXT_COLS))
    return 0;

  for (r = 0; r < TEXT_ROWS; r++) {
    run_start = -1;
    for (c = 0; c <= TEXT_COLS; c++) {
      if (c < TEXT_COLS && cell_mask[r * TEXT_COLS + c]) {
        if (run_start < 0)
          run_start = c;
      } else if (run_start >= 0) {
        px = run_start * FONT_WIDTH - crop_x;
        py = r * FONT_HEIGHT - crop_y;
        pw = (c - run_start) * FONT_WIDTH;
        ph = FONT_HEIGHT;
        x0 = ClampI64(px, 0, dc->width);
        y0 = ClampI64(py, 0, dc->height);
        x1 = ClampI64(px + pw, 0, dc->width);
        y1 = ClampI64(py + ph, 0, dc->height);
        if (x1 > x0 && y1 > y0) {
          PutGDRedactRect(dc, px, py, pw, ph, BLACK);
          painted++;
        }
        run_start = -1;
      }
    }
  }
  return painted;
}

// Ring-0 DolDoc (CDoc) Quick Redact: scans live visible tasks and immediately
// blacks out every detected email and secret token cell on dc.
I64 PutGDQuickRedact(CDC *dc, I64 crop_x = 0, I64 crop_y = 0)
{
  U8 *cell_mask;
  I64 hits, mask_len;

  putgd_last_box_cnt = 0;
  if (!dc || !dc->body)
    return 0;

  mask_len = TEXT_ROWS * TEXT_COLS;
  cell_mask = MAlloc(mask_len);
  if (!cell_mask)
    return 0;

  hits = PutGDScanQuickRedactMask(cell_mask, mask_len);
  PutGDApplyRedactMask(dc, cell_mask, mask_len, crop_x, crop_y);
  Free(cell_mask);
  return hits;
}

// Interactive manual rectangle redaction editor over a captured CDC.
// Drag with left mouse button to paint solid black redaction boxes;
// press Q to also run Ring-0 Quick Redact, Enter/Esc when finished.
static CDC *putgd_edit_dc = NULL;
static Bool putgd_edit_drag = FALSE;
static I64 putgd_edit_x1 = 0, putgd_edit_y1 = 0, putgd_edit_x2 = 0, putgd_edit_y2 = 0;
static U0 (*putgd_edit_prev_cb)(CDC *dc) = NULL;

static U0 PutGDRedactOverlayCB(CDC *dc)
{
  I64 ox, oy, rx1, ry1, rx2, ry2;
  if (putgd_edit_prev_cb)
    (*putgd_edit_prev_cb)(dc);
  if (!putgd_edit_dc)
    return;

  ox = (GR_WIDTH - putgd_edit_dc->width) >> 1;
  oy = (GR_HEIGHT - putgd_edit_dc->height) >> 1;
  if (ox < 0) ox = 0;
  if (oy < 0) oy = 0;

  GrBlot(dc, ox, oy, putgd_edit_dc);
  dc->color = YELLOW;
  GrBorder(dc, ox, oy, ox + putgd_edit_dc->width - 1, oy + putgd_edit_dc->height - 1);

  if (putgd_edit_drag) {
    rx1 = MinI64(putgd_edit_x1, putgd_edit_x2);
    ry1 = MinI64(putgd_edit_y1, putgd_edit_y2);
    rx2 = MaxI64(putgd_edit_x1, putgd_edit_x2);
    ry2 = MaxI64(putgd_edit_y1, putgd_edit_y2);
    dc->color = RED;
    GrBorder(dc, rx1, ry1, rx2, ry2);
  }

  dc->color = BLACK;
  GrRect(dc, 8, 8, 420, 14);
  dc->color = YELLOW;
  GrPrint(dc, 12, 11, "put.gd Redact: Drag box | Enter/Esc=Done");
}

I64 PutGDRedactInteractive(CDC *dc)
{
  I64 key, sc, added = 0;
  I64 ox, oy, rx1, ry1, rx2, ry2;
  Bool done = FALSE;

  if (!dc)
    return 0;

  ox = (GR_WIDTH - dc->width) >> 1;
  oy = (GR_HEIGHT - dc->height) >> 1;
  if (ox < 0) ox = 0;
  if (oy < 0) oy = 0;

  putgd_edit_dc = dc;
  putgd_edit_drag = FALSE;
  putgd_edit_prev_cb = gr.fp_final_scrn_update;
  gr.fp_final_scrn_update = &PutGDRedactOverlayCB;

  while (ms.lb)
    Sleep(10);

  while (!done) {
    if (ScanKey(&key, &sc)) {
      if (key == CH_ESC || key == CH_SHIFT_ESC || key == '\n' || key == '\r') {
        done = TRUE;
        break;
      }
    }
    if (!putgd_edit_drag) {
      if (ms.lb) {
        putgd_edit_drag = TRUE;
        putgd_edit_x1 = ClampI64(ms.pos.x, 0, GR_WIDTH - 1);
        putgd_edit_y1 = ClampI64(ms.pos.y, 0, GR_HEIGHT - 1);
        putgd_edit_x2 = putgd_edit_x1;
        putgd_edit_y2 = putgd_edit_y1;
      }
    } else {
      putgd_edit_x2 = ClampI64(ms.pos.x, 0, GR_WIDTH - 1);
      putgd_edit_y2 = ClampI64(ms.pos.y, 0, GR_HEIGHT - 1);
      if (!ms.lb) {
        putgd_edit_drag = FALSE;
        rx1 = MinI64(putgd_edit_x1, putgd_edit_x2) - ox;
        ry1 = MinI64(putgd_edit_y1, putgd_edit_y2) - oy;
        rx2 = MaxI64(putgd_edit_x1, putgd_edit_x2) - ox;
        ry2 = MaxI64(putgd_edit_y1, putgd_edit_y2) - oy;
        if ((rx2 - rx1) >= 2 && (ry2 - ry1) >= 2) {
          PutGDRedactRect(dc, rx1, ry1, rx2 - rx1 + 1, ry2 - ry1 + 1, BLACK);
          added++;
        }
      }
    }
    Sleep(15);
  }

  putgd_edit_dc = NULL;
  putgd_edit_drag = FALSE;
  gr.fp_final_scrn_update = putgd_edit_prev_cb;
  putgd_edit_prev_cb = NULL;
  Refresh(0, FALSE);
  return added;
}

#endif
