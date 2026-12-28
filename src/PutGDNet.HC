// PutGDNet.HC - SnailNet TCP/HTTP POST uploader, sys_clip_doc clipboard, PC-speaker chirp

#ifndef PUTGD_NET_HC
#define PUTGD_NET_HC

#include "::/Adam/Net/Socket"

#define PUTGD_DLR          0x24
#define PUTGD_MAX_HOST_LEN 127
#define PUTGD_MAX_PATH_LEN 127
#define PUTGD_MAX_URL_LEN  255

U8 putgd_upload_host[128] = "10.0.2.2";
I64 putgd_upload_port = 8080;
U8 putgd_upload_path[128] = "/upload";
U8 putgd_last_url[256] = "";

// Prints a string into a DolDoc literally, escaping every 0x24 (dollar) as two 0x24 bytes
// so untrusted text can never inject DolDoc commands or markup.
U0 PutGDDocPrintLiteral(CDoc *doc, U8 *s)
{
  I64 ch;
  if (!doc || !s)
    return;
  while ((ch = *s++) != 0) {
    if (ch == PUTGD_DLR)
      DocPrint(doc, "%c%c", PUTGD_DLR, PUTGD_DLR);
    else if (ch == '%')
      DocPrint(doc, "%%");
    else
      DocPrint(doc, "%c", ch);
  }
}

// Copies plain text into Shrine / TempleOS global clipboard (sys_clip_doc)
// without interpreting DolDoc commands.
U0 PutGDCopyToClip(U8 *text)
{
  if (!text)
    return;
  ClipDel;
  PutGDDocPrintLiteral(sys_clip_doc, text);
}

// Plays a cheerful 3-note PC-speaker chime on upload completion.
U0 PutGDChirp()
{
  Snd(62);
  Sleep(55);
  Snd(66);
  Sleep(55);
  Snd(74);
  Sleep(90);
  Snd;
}

// Validates an upload host (1..127 chars, safe hostname/IPv4 chars, no CR/LF/spaces/0x24).
Bool PutGDValidateHost(U8 *host)
{
  I64 len, i, ch;
  if (!host || !host[0])
    return FALSE;
  len = StrLen(host);
  if (len <= 0 || len > PUTGD_MAX_HOST_LEN)
    return FALSE;
  for (i = 0; i < len; i++) {
    ch = host[i];
    if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
          (ch >= '0' && ch <= '9') || ch == '.' || ch == '-'))
      return FALSE;
  }
  return TRUE;
}

// Validates an HTTP request path (starts with '/', 1..127 chars, no whitespace/CR/LF/0x24).
Bool PutGDValidatePath(U8 *path)
{
  I64 len, i, ch;
  if (!path || path[0] != '/')
    return FALSE;
  len = StrLen(path);
  if (len <= 0 || len > PUTGD_MAX_PATH_LEN)
    return FALSE;
  for (i = 0; i < len; i++) {
    ch = path[i];
    if (ch <= 0x20 || ch >= 0x7F || ch == PUTGD_DLR ||
        ch == '"' || ch == '\'' || ch == '\\')
      return FALSE;
  }
  return TRUE;
}

// Validates an HTTP/HTTPS response URL (<=255 chars, printable RFC 3986 subset,
// no quotes, backslashes, DolDoc 0x24, whitespace, or control chars).
Bool PutGDValidateUrl(U8 *url)
{
  I64 len, i, ch;
  if (!url || !url[0])
    return FALSE;
  if (StrNCmp(url, "http://", 7) != 0 && StrNCmp(url, "https://", 8) != 0)
    return FALSE;
  len = StrLen(url);
  if (len < 10 || len > PUTGD_MAX_URL_LEN)
    return FALSE;
  for (i = 0; i < len; i++) {
    ch = url[i];
    if (ch <= 0x20 || ch >= 0x7F)
      return FALSE;
    if (ch == PUTGD_DLR || ch == '"' || ch == '\'' || ch == '\\' ||
        ch == '`' || ch == '<' || ch == '>')
      return FALSE;
  }
  return TRUE;
}

// Escapes src for embedding inside a DolDoc LM="...\"<here>\"..." macro string.
// Escapes \, ", and dollar (0x24). Rejects control chars or output overflow.
Bool PutGDEscapeMacroStr(U8 *dst, I64 dst_sz, U8 *src)
{
  I64 i = 0, o = 0, ch;
  if (!dst || dst_sz < 4 || !src)
    return FALSE;
  while ((ch = src[i++]) != 0) {
    if (ch < 0x20 || ch >= 0x7F)
      return FALSE;
    if (ch == PUTGD_DLR) {
      if (o + 2 >= dst_sz)
        return FALSE;
      dst[o++] = PUTGD_DLR;
      dst[o++] = PUTGD_DLR;
    } else if (ch == '"' || ch == '\\') {
      if (o + 4 >= dst_sz)
        return FALSE;
      dst[o++] = '\\';
      dst[o++] = '\\';
      dst[o++] = '\\';
      dst[o++] = ch(U8);
    } else {
      if (o + 1 >= dst_sz)
        return FALSE;
      dst[o++] = ch(U8);
    }
  }
  dst[o] = 0;
  return TRUE;
}

// Parses dotted-quad IPv4 literal into network byte order U32 (matches inet_aton).
static Bool PutGDParseIPv4(U8 *s, U32 *out_s_addr)
{
  I64 octets[4];
  I64 idx = 0, val = 0, digits = 0;
  I64 ch;

  if (!s || !s[0])
    return FALSE;

  while (TRUE) {
    ch = *s++;
    if (ch >= '0' && ch <= '9') {
      val = val * 10 + (ch - '0');
      digits++;
      if (val > 255 || digits > 3)
        return FALSE;
    } else if (ch == '.' || ch == 0) {
      if (digits == 0 || idx >= 4)
        return FALSE;
      octets[idx++] = val;
      val = 0;
      digits = 0;
      if (ch == 0)
        break;
    } else {
      return FALSE;
    }
  }

  if (idx != 4)
    return FALSE;

  *out_s_addr = (octets[0] | (octets[1] << 8) | (octets[2] << 16) | (octets[3] << 24))(U32);
  return TRUE;
}

// Connects over Shrine SnailNet (direct IPv4 connect for dotted-quad literals on
// native PCNet stack so no DNS query is issued; create_connection otherwise).
static I64 PutGDConnect(U8 *host, U16 port)
{
  U32 ip_addr = 0;
  sockaddr_in addr;
  I64 sockfd;

  SocketInit();

  if (SNAILNET_NATIVE_DRIVER != NULL && PutGDParseIPv4(host, &ip_addr)) {
    sockfd = socket(AF_INET, SOCK_STREAM);
    if (sockfd < 0)
      return -1;
    MemSet(&addr, 0, sizeof(sockaddr_in));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = ip_addr;
    if (connect(sockfd, &addr, sizeof(sockaddr_in)) < 0) {
      close(sockfd);
      return -1;
    }
    return sockfd;
  }

  return create_connection(host, port);
}

// Sends exact byte count in SnailNet-friendly chunks.
// Note: Shrine v5.05.1 TcpSocketSendto returns 0 after draining all requested
// bytes, while SnailLib serial mode uses a 1-byte length field (max 255).
static Bool PutGDSendAll(I64 sock, U8 *data, I64 len)
{
  I64 off = 0, step, rc;
  I64 chunk_max = 512;
#ifdef TCP_STATE_ESTABLISHED
  CTcpSocket *ts = NULL;
  I64 wait_loops;
#endif

  if (SNAILNET_NATIVE_DRIVER == NULL)
    chunk_max = 192;
#ifdef TCP_STATE_ESTABLISHED
  else
    ts = sock(CTcpSocket *);
#endif

  while (off < len) {
    step = len - off;
    if (step > chunk_max)
      step = chunk_max;
#ifdef TCP_STATE_ESTABLISHED
    if (ts) {
      if (ts->state != TCP_STATE_ESTABLISHED)
        return FALSE;
      // Work around Shrine v5.05.1 TcpSocketHandle missing ntohs(hdr->window_size)
      if (ts->snd_wnd < step)
        ts->snd_wnd = 4096;
    }
#endif
    rc = send(sock, data + off, step, 0);
    if (rc < 0)
      return FALSE;
    off += step;
#ifdef TCP_STATE_ESTABLISHED
    if (ts) {
      wait_loops = 0;
      while (ts->state == TCP_STATE_ESTABLISHED && ts->send_buf_first && wait_loops < 4000) {
        Yield;
        if ((wait_loops & 31) == 31)
          Sleep(1);
        wait_loops++;
      }
      if (ts->state == TCP_STATE_CLOSED)
        return FALSE;
      if (off < len && ts->state != TCP_STATE_ESTABLISHED)
        return FALSE;
    } else {
      Yield;
    }
#else
    Yield;
#endif
  }
  return TRUE;
}

// Uploads raw PNG bytes via HTTP/1.0 POST over SnailNet.
// Writes validated returned URL into url_out, copies it to sys_clip_doc, and chirps.
// Returns 0 on success, negative error code on failure.
I64 PutGDUploadPng(U8 *png_data, I64 png_len, I64 redact_cnt,
    U8 *url_out, I64 url_out_sz,
    U8 *host_override = NULL, I64 port_override = 0, U8 *path_override = NULL)
{
  U8 *host = putgd_upload_host;
  I64 port = putgd_upload_port;
  U8 *path = putgd_upload_path;
  U8 hdr[512];
  U8 line[256];
  U8 raw_body[PUTGD_MAX_URL_LEN + 16];
  U8 extra_ch;
  I64 sock, rc, status_code = -1, content_len = -1;
  I64 body_got = 0, max_read, max_url, want, got;
  Bool truncated = FALSE;
  U8 *delim;

  if (host_override && host_override[0])
    host = host_override;
  if (port_override > 0)
    port = port_override;
  if (path_override && path_override[0])
    path = path_override;

  if (!png_data || png_len <= 0 || !url_out || url_out_sz < 16)
    return -1;

  url_out[0] = 0;

  // Enforce strict bounds before formatting HTTP request header into hdr[512]
  if (!PutGDValidateHost(host) || !PutGDValidatePath(path) ||
      port < 1 || port > 65535)
    return -100;

  sock = PutGDConnect(host, port(U16));
  if (sock < 0)
    return -101;

  StrPrint(hdr,
    "POST %s HTTP/1.0\r\n"
    "Host: %s:%d\r\n"
    "User-Agent: put.gd-holyc/1.0 (Shrine)\r\n"
    "Content-Type: image/png\r\n"
    "Content-Length: %d\r\n"
    "X-PutGD-Redacted: %d\r\n"
    "Connection: close\r\n\r\n",
    path, host, port, png_len, redact_cnt);

  if (!PutGDSendAll(sock, hdr, StrLen(hdr))) {
    close(sock);
    return -102;
  }

  if (!PutGDSendAll(sock, png_data, png_len)) {
    close(sock);
    return -103;
  }

  // Read HTTP status line
  rc = recvLine(sock, line, sizeof(line), 0);
  if (rc <= 0) {
    close(sock);
    return -104;
  }
  delim = StrFirstOcc(line, " ");
  if (!delim || StrNCmp(line, "HTTP/", 5) != 0) {
    close(sock);
    return -105;
  }
  status_code = Str2I64(delim + 1);
  if (status_code < 200 || status_code > 299) {
    close(sock);
    return -status_code;
  }

  // Read response headers until blank line
  while (TRUE) {
    rc = recvLine(sock, line, sizeof(line), 0);
    if (rc < 0) {
      close(sock);
      return -106;
    }
    if (rc == 0)
      break;
    delim = StrFirstOcc(line, ":");
    if (delim) {
      *delim = 0;
      delim++;
      while (*delim == ' ')
        delim++;
      if (!StrICmp(line, "Content-Length"))
        content_len = Str2I64(delim);
    }
  }

  // Enforce strict URL size limit (never exceed putgd_last_url[256] or url_out_sz)
  max_url = url_out_sz - 1;
  if (max_url > PUTGD_MAX_URL_LEN)
    max_url = PUTGD_MAX_URL_LEN;

  max_read = sizeof(raw_body) - 1;
  if (content_len > max_read) {
    close(sock);
    return -108;
  }

  want = max_read;
  if (content_len >= 0 && content_len < want)
    want = content_len;

  while (body_got < want) {
    got = recv(sock, raw_body + body_got, want - body_got, 0);
    if (got <= 0)
      break;
    body_got += got;
  }

  // If Content-Length was omitted and buffer filled completely, detect overflow
  if (content_len < 0 && body_got == want) {
    if (recv(sock, &extra_ch, 1, 0) > 0)
      truncated = TRUE;
  }
  raw_body[body_got] = 0;
  close(sock);

  if (truncated)
    return -108;

  // Trim trailing whitespace / CR / LF
  while (body_got > 0 &&
         (raw_body[body_got - 1] == '\n' || raw_body[body_got - 1] == '\r' ||
          raw_body[body_got - 1] == ' '  || raw_body[body_got - 1] == '\t')) {
    raw_body[--body_got] = 0;
  }

  if (body_got == 0)
    return -107;
  if (body_got > max_url)
    return -108;
  if (!PutGDValidateUrl(raw_body))
    return -109;

  StrCpy(url_out, raw_body);
  StrCpy(putgd_last_url, raw_body);
  PutGDCopyToClip(raw_body);
  PutGDChirp();
  return 0;
}

#endif
