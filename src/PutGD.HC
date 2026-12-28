// PutGD.HC - put.gd for Shrine (TempleOS) in pure HolyC
// Whole-screen / interactive region capture from Ring-0 gr.dc2,
// Ring-0 DolDoc Quick Redact + manual redaction, pure-HolyC 4-bit PNG encoder,
// SnailNet HTTP POST upload with sys_clip_doc + PC-speaker chirp,
// and native DolDoc History (~/PutGD/History.DD) with inline 16-color sprites.

#ifndef PUTGD_HC
#define PUTGD_HC

#include "PutGDPng.HC"
#include "PutGDCapture.HC"
#include "PutGDRedact.HC"
#include "PutGDNet.HC"
#include "PutGDHistory.HC"

#define PUTGD_ACT_CAPTURE_SCREEN  1
#define PUTGD_ACT_CAPTURE_REGION  2
#define PUTGD_ACT_QUICK_REDACT    3
#define PUTGD_ACT_MANUAL_REDACT   4
#define PUTGD_ACT_UPLOAD          5
#define PUTGD_ACT_COPY_URL        6
#define PUTGD_ACT_HISTORY         7
#define PUTGD_ACT_SETTINGS        8
#define PUTGD_ACT_QUIT            9

static CDC *putgd_cur_dc = NULL;
static I64 putgd_cur_crop_x = 0;
static I64 putgd_cur_crop_y = 0;
static I64 putgd_cur_redacts = 0;
static U8 *putgd_pending_mask = NULL;
static I64 putgd_pending_mask_len = 0;
static I64 putgd_pending_span_cnt = 0;
static Bool putgd_pending_applied = FALSE;
static U8 putgd_status_msg[384] = "Ready. Capture a screen or region to begin.";

class CPutGDSettingsForm {
  U8 host[128] format "$$DA-P,LEN=127,A=\"Upload Host :%s\"$$\n";
  I64 port     format "$$DA,A=\"Upload Port :%d\"$$\n";
  U8 path[128] format "$$DA-P,LEN=127,A=\"Upload Path :%s\"$$\n";
};

U0 PutGDFreeCurrent()
{
  if (putgd_cur_dc) {
    DCDel(putgd_cur_dc);
    putgd_cur_dc = NULL;
  }
  if (putgd_pending_mask) {
    Free(putgd_pending_mask);
    putgd_pending_mask = NULL;
  }
  putgd_cur_crop_x = 0;
  putgd_cur_crop_y = 0;
  putgd_cur_redacts = 0;
  putgd_pending_mask_len = 0;
  putgd_pending_span_cnt = 0;
  putgd_pending_applied = FALSE;
}

// Captures the full screen and snapshots the live CDoc redaction cell mask
// immediately in one step so subsequent Quick Redact always matches capture pixels.
static Bool PutGDCaptureCurrentScreen()
{
  CDC *dc;
  U8 *mask;
  I64 mask_len, spans;

  PutGDFreeCurrent();
  dc = PutGDCaptureScreen();
  if (!dc)
    return FALSE;

  mask_len = TEXT_ROWS * TEXT_COLS;
  mask = MAlloc(mask_len);
  if (!mask) {
    DCDel(dc);
    return FALSE;
  }
  spans = PutGDScanQuickRedactMask(mask, mask_len);

  putgd_cur_dc = dc;
  putgd_cur_crop_x = 0;
  putgd_cur_crop_y = 0;
  putgd_pending_mask = mask;
  putgd_pending_mask_len = mask_len;
  putgd_pending_span_cnt = spans;
  putgd_pending_applied = FALSE;
  return TRUE;
}

// Interactive region capture that also snapshots the capture-time CDoc cell mask.
static Bool PutGDCaptureCurrentRegion()
{
  CDC *dc;
  U8 *mask;
  I64 cx = 0, cy = 0, mask_len, spans;

  PutGDFreeCurrent();
  dc = PutGDCaptureRegionInteractive(&cx, &cy);
  if (!dc)
    return FALSE;

  mask_len = TEXT_ROWS * TEXT_COLS;
  mask = MAlloc(mask_len);
  if (!mask) {
    DCDel(dc);
    return FALSE;
  }
  spans = PutGDScanQuickRedactMask(mask, mask_len);

  putgd_cur_dc = dc;
  putgd_cur_crop_x = cx;
  putgd_cur_crop_y = cy;
  putgd_pending_mask = mask;
  putgd_pending_mask_len = mask_len;
  putgd_pending_span_cnt = spans;
  putgd_pending_applied = FALSE;
  return TRUE;
}

U0 PutGDEditSettings()
{
  CPutGDSettingsForm *sf = CAlloc(sizeof(CPutGDSettingsForm));
  StrCpy(sf->host, putgd_upload_host);
  sf->port = putgd_upload_port;
  StrCpy(sf->path, putgd_upload_path);
  if (PopUpForm(sf)) {
    if (!PutGDValidateHost(sf->host) || !PutGDValidatePath(sf->path) ||
        sf->port < 1 || sf->port > 65535) {
      StrCpy(putgd_status_msg, "Invalid endpoint (check host, port 1..65535, /path).");
    } else {
      StrCpy(putgd_upload_host, sf->host);
      putgd_upload_port = sf->port;
      StrCpy(putgd_upload_path, sf->path);
      // Bounded: max 25 + 127 + 5 + 127 = 284 bytes < sizeof(putgd_status_msg) (384)
      StrPrint(putgd_status_msg, "Endpoint updated: http://%s:%d%s",
               putgd_upload_host, putgd_upload_port, putgd_upload_path);
    }
  }
  Free(sf);
}

// Scriptable one-shot capture + optional Ring-0 Quick Redact + PNG save + SnailNet upload.
// Returns 0 on success, negative error code on failure.
I64 PutGDCaptureAndUpload(Bool do_redact = TRUE,
    U8 *host_override = NULL, I64 port_override = 0, U8 *path_override = NULL)
{
  U8 *png_buf = NULL;
  I64 png_len = 0, rc = 0, redacts = 0;
  U8 shot_path[128];
  U8 url_buf[256];

  // Snapshot capture pixels AND live CDoc redaction cell mask together immediately
  if (!PutGDCaptureCurrentScreen())
    return -1;

  if (do_redact) {
    putgd_last_box_cnt = 0;
    redacts = PutGDApplyRedactMask(putgd_cur_dc, putgd_pending_mask,
                                   putgd_pending_mask_len, 0, 0);
    putgd_pending_applied = TRUE;
    putgd_cur_redacts = redacts;
  }

  if (!PutGDEncodePng(putgd_cur_dc, &png_buf, &png_len))
    return -2;

  if (!PutGDNextShotPath(shot_path, sizeof(shot_path))) {
    Free(png_buf);
    StrCpy(putgd_status_msg, "Failed to allocate unused screenshot filename.");
    return -3;
  }

  FileWrite(shot_path, png_buf, png_len);
  "put.gd: PNG %d bytes (%d redacted) -> uploading...\n", png_len, redacts;

  rc = PutGDUploadPng(png_buf, png_len, redacts, url_buf, sizeof(url_buf),
                      host_override, port_override, path_override);
  Free(png_buf);

  if (rc == 0) {
    PutGDRecordHistory(putgd_cur_dc, shot_path, url_buf, redacts);
    StrPrint(putgd_status_msg, "Uploaded %d B (%d redacted) -> URL copied!",
             png_len, redacts);
    "put.gd: uploaded -> %s\n", url_buf;
  } else {
    PutGDRecordHistory(putgd_cur_dc, shot_path, "", redacts);
    StrPrint(putgd_status_msg, "Saved %s (upload err %d)", shot_path, rc);
    "put.gd: upload failed (rc=%d), saved %s\n", rc, shot_path;
  }

  return rc;
}

// Renders the interactive native DolDoc UI for put.gd.
U0 PutGD()
{
  I64 act, hits, boxes;
  U8 *png_buf;
  I64 png_len, rc;
  U8 shot_path[128];
  U8 url_buf[256];
  CDoc *menu;

  while (TRUE) {
    menu = DocNew;
    DocPrint(menu,
      "%cFG,5%c================================================%cFG%c\n"
      "%cFG,4%c  put.gd for Shrine %cFG,0%c(Ring-0 HolyC / SnailNet)%cFG%c\n"
      "%cFG,5%c================================================%cFG%c\n\n",
      PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR,
      PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR,
      PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR);

    DocPrint(menu, "Endpoint : %cFG,3%chttp://", PUTGD_DLR, PUTGD_DLR);
    PutGDDocPrintLiteral(menu, putgd_upload_host);
    DocPrint(menu, ":%d", putgd_upload_port);
    PutGDDocPrintLiteral(menu, putgd_upload_path);
    DocPrint(menu, "%cFG%c\n", PUTGD_DLR, PUTGD_DLR);

    if (putgd_cur_dc) {
      DocPrint(menu, "Buffer   : %cFG,2%c%dx%d ready%cFG%c (redacted: %d)\n",
               PUTGD_DLR, PUTGD_DLR,
               putgd_cur_dc->width, putgd_cur_dc->height,
               PUTGD_DLR, PUTGD_DLR, putgd_cur_redacts);
    } else {
      DocPrint(menu, "Buffer   : %cFG,8%c(empty)%cFG%c\n",
               PUTGD_DLR, PUTGD_DLR, PUTGD_DLR, PUTGD_DLR);
    }

    if (putgd_last_url[0]) {
      DocPrint(menu, "Last URL : %cFG,1%c", PUTGD_DLR, PUTGD_DLR);
      PutGDDocPrintLiteral(menu, putgd_last_url);
      DocPrint(menu, "%cFG%c\n", PUTGD_DLR, PUTGD_DLR);
    }

    DocPrint(menu, "Status   : %cFG,6%c", PUTGD_DLR, PUTGD_DLR);
    PutGDDocPrintLiteral(menu, putgd_status_msg);
    DocPrint(menu, "%cFG%c\n\n", PUTGD_DLR, PUTGD_DLR);

    DocPrint(menu, "  %cBT,\"[1] Capture Screen\",LE=%d%c   ",
             PUTGD_DLR, PUTGD_ACT_CAPTURE_SCREEN, PUTGD_DLR);
    DocPrint(menu, "%cBT,\"[2] Capture Region\",LE=%d%c\n\n\n",
             PUTGD_DLR, PUTGD_ACT_CAPTURE_REGION, PUTGD_DLR);

    DocPrint(menu, "  %cBT,\"[3] Quick Redact\",LE=%d%c     ",
             PUTGD_DLR, PUTGD_ACT_QUICK_REDACT, PUTGD_DLR);
    DocPrint(menu, "%cBT,\"[4] Manual Redact\",LE=%d%c\n\n\n",
             PUTGD_DLR, PUTGD_ACT_MANUAL_REDACT, PUTGD_DLR);

    DocPrint(menu, "  %cBT,\"[5] Upload (SnailNet)\",LE=%d%c  ",
             PUTGD_DLR, PUTGD_ACT_UPLOAD, PUTGD_DLR);
    DocPrint(menu, "%cBT,\"[6] Copy Last URL\",LE=%d%c\n\n\n",
             PUTGD_DLR, PUTGD_ACT_COPY_URL, PUTGD_DLR);

    DocPrint(menu, "  %cBT,\"[7] Open History\",LE=%d%c   ",
             PUTGD_DLR, PUTGD_ACT_HISTORY, PUTGD_DLR);
    DocPrint(menu, "%cBT,\"[8] Settings\",LE=%d%c   ",
             PUTGD_DLR, PUTGD_ACT_SETTINGS, PUTGD_DLR);
    DocPrint(menu, "%cBT,\"[9] Quit\",LE=%d%c\n\n",
             PUTGD_DLR, PUTGD_ACT_QUIT, PUTGD_DLR);

    act = PopUpMenu(menu);
    DocDel(menu);

    if (act == DOCM_CANCEL || act == PUTGD_ACT_QUIT)
      break;

    switch (act) {
      case PUTGD_ACT_CAPTURE_SCREEN:
        Sleep(120);
        if (PutGDCaptureCurrentScreen()) {
          StrPrint(putgd_status_msg, "Captured %dx%d screen (%d redactable span(s)).",
                   putgd_cur_dc->width, putgd_cur_dc->height, putgd_pending_span_cnt);
        } else
          StrCpy(putgd_status_msg, "Screen capture failed.");
        break;

      case PUTGD_ACT_CAPTURE_REGION:
        Sleep(120);
        if (PutGDCaptureCurrentRegion()) {
          StrPrint(putgd_status_msg, "Captured %dx%d region at (%d,%d).",
                   putgd_cur_dc->width, putgd_cur_dc->height,
                   putgd_cur_crop_x, putgd_cur_crop_y);
        } else
          StrCpy(putgd_status_msg, "Region capture cancelled.");
        break;

      case PUTGD_ACT_QUICK_REDACT:
        if (!putgd_cur_dc) {
          Sleep(120);
          PutGDCaptureCurrentScreen();
        }
        if (putgd_cur_dc) {
          if (putgd_pending_applied) {
            StrCpy(putgd_status_msg, "Quick Redact already applied to current capture.");
          } else {
            putgd_last_box_cnt = 0;
            hits = PutGDApplyRedactMask(putgd_cur_dc, putgd_pending_mask,
                                        putgd_pending_mask_len,
                                        putgd_cur_crop_x, putgd_cur_crop_y);
            putgd_pending_applied = TRUE;
            putgd_cur_redacts += hits;
            StrPrint(putgd_status_msg, "Quick Redact covered %d run(s) from capture.", hits);
          }
        }
        break;

      case PUTGD_ACT_MANUAL_REDACT:
        if (!putgd_cur_dc) {
          Sleep(120);
          PutGDCaptureCurrentScreen();
        }
        if (putgd_cur_dc) {
          boxes = PutGDRedactInteractive(putgd_cur_dc);
          putgd_cur_redacts += boxes;
          StrPrint(putgd_status_msg, "Manual Redact added %d box(es).", boxes);
        }
        break;

      case PUTGD_ACT_UPLOAD:
        if (!putgd_cur_dc) {
          Sleep(120);
          PutGDCaptureCurrentScreen();
        }
        if (putgd_cur_dc) {
          png_buf = NULL;
          png_len = 0;
          if (PutGDEncodePng(putgd_cur_dc, &png_buf, &png_len)) {
            if (!PutGDNextShotPath(shot_path, sizeof(shot_path))) {
              Free(png_buf);
              StrCpy(putgd_status_msg, "Failed to allocate unused screenshot filename.");
            } else {
              FileWrite(shot_path, png_buf, png_len);
              rc = PutGDUploadPng(png_buf, png_len, putgd_cur_redacts,
                                  url_buf, sizeof(url_buf));
              Free(png_buf);
              if (rc == 0) {
                PutGDRecordHistory(putgd_cur_dc, shot_path, url_buf, putgd_cur_redacts);
                StrPrint(putgd_status_msg, "Uploaded %d B -> copied URL to clipboard!", png_len);
              } else {
                PutGDRecordHistory(putgd_cur_dc, shot_path, "", putgd_cur_redacts);
                StrPrint(putgd_status_msg, "Saved %s (SnailNet upload err %d)", shot_path, rc);
              }
            }
          } else {
            StrCpy(putgd_status_msg, "PNG encoding failed.");
          }
        }
        break;

      case PUTGD_ACT_COPY_URL:
        if (putgd_last_url[0]) {
          PutGDCopyToClip(putgd_last_url);
          StrCpy(putgd_status_msg, "Copied last URL to sys_clip_doc.");
        } else {
          StrCpy(putgd_status_msg, "No uploaded URL yet.");
        }
        break;

      case PUTGD_ACT_HISTORY:
        PutGDOpenHistory();
        break;

      case PUTGD_ACT_SETTINGS:
        PutGDEditSettings();
        break;
    }
  }
}

// Automated end-to-end self-test helper used by the Kubernetes proof runner.
// Displays synthetic sensitive data in the active DolDoc terminal, captures
// from gr.dc2, runs Ring-0 Quick Redact, uploads PNG over SnailNet, and
// writes a receipt file ~/PutGD/e2e_result.txt.
I64 PutGDE2EProof(U8 *host = "10.0.2.2", I64 port = 8080)
{
  I64 rc;
  U8 report[512];
  U8 rpath[128];

  WinMax;
  DocClear;
  "=== put.gd Shrine Ring-0 E2E Proof ===\n\n";
  "Synthetic contact : test.user@example.org\n";
  "Synthetic secret  : token=demo_placeholder_9999\n";
  "Non-sensitive     : Shrine 640x480 16-color VGA\n\n";
  DocRecalc(DocPut);
  Refresh(0, FALSE);
  Sleep(250);
  Refresh(0, FALSE);

  rc = PutGDCaptureAndUpload(TRUE, host, port, "/upload");
  "E2E rc=%d redacts=%d boxes=%d url=%s\n",
    rc, putgd_cur_redacts, putgd_last_box_cnt, putgd_last_url;

  PutGDEnsureDir();
  StrPrint(rpath, "%s/e2e_result.txt", PutGDDir());
  StrPrint(report, "rc=%d\nredacts=%d\nboxes=%d\nurl=%s\n",
           rc, putgd_cur_redacts, putgd_last_box_cnt, putgd_last_url);
  FileWrite(rpath, report, StrLen(report));
  return rc;
}

#endif
