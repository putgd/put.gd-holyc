// PutGDNet.HC - SnailNet TCP/HTTP POST uploader, sys_clip_doc clipboard, PC-speaker chirp

#ifndef PUTGD_NET_HC
#define PUTGD_NET_HC

#include "::/Adam/Net/Socket"

U8 putgd_upload_host[128] = "10.0.2.2";
I64 putgd_upload_port = 8080;
U8 putgd_upload_path[128] = "/upload";
U8 putgd_last_url[256] = "";

// Copies plain text into Shrine / TempleOS global clipboard (sys_clip_doc).
U0 PutGDCopyToClip(U8 *text)
{
  if (!text)
    return;
  ClipDel;
  DocPrint(sys_clip_doc, "%s", text);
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
      if (ts->state != TCP_STATE_ESTABLISHED)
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
// Writes returned URL into url_out, copies it to sys_clip_doc, and chirps.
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
  I64 sock, rc, status_code = -1, content_len = -1;
  I64 body_got = 0, want, got;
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

  // Read response body (uploaded URL)
  want = url_out_sz - 1;
  if (content_len >= 0 && content_len < want)
    want = content_len;

  while (body_got < want) {
    got = recv(sock, url_out + body_got, want - body_got, 0);
    if (got <= 0)
      break;
    body_got += got;
  }
  url_out[body_got] = 0;

  // Trim trailing whitespace / CR / LF
  while (body_got > 0 &&
         (url_out[body_got - 1] == '\n' || url_out[body_got - 1] == '\r' ||
          url_out[body_got - 1] == ' '  || url_out[body_got - 1] == '\t')) {
    url_out[--body_got] = 0;
  }

  close(sock);

  if (body_got == 0)
    return -107;

  StrCpy(putgd_last_url, url_out);
  PutGDCopyToClip(url_out);
  PutGDChirp();
  return 0;
}

#endif
