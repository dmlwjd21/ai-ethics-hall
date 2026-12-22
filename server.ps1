# AI 윤리 체험관 - 선생님 PC용 실시간 투표 서버
# 이 창을 닫으면 서버가 꺼지고, 모인 투표도 함께 사라집니다.
param([int]$Port = 8765, [switch]$NoBrowser)
$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class ClassServer {
  static readonly object Gate = new object();
  static Dictionary<string, Dictionary<string, int[]>> votes = new Dictionary<string, Dictionary<string, int[]>>();
  static Dictionary<string, int> epochs = new Dictionary<string, int>();
  static Dictionary<string, string> props = new Dictionary<string, string>();
  static Dictionary<string, DateTime> seen = new Dictionary<string, DateTime>();
  class Note { public int Id; public string Cid, Act, Who, Title, Time; public List<string[]> Items; }
  static List<Note> notes = new List<Note>();
  static int noteId = 0, noteVer = 0;
  static string dir, csv;
  static string sid = NewId(), cur = "", page;
  static int port;
  static TcpListener listener;
  static readonly Regex KeyRe = new Regex("^[a-z]{2,8}\\.[A-Za-z0-9_]{1,12}$"), CidRe = new Regex("^[a-z0-9]{12,40}$");

  static string NewId() { return Guid.NewGuid().ToString("N").Substring(0, 12); }

  public static void Start(int p, string file, string folder) {
    port = p; page = file; dir = folder; NewCsv();
    ThreadPool.SetMinThreads(64, 64);
    listener = new TcpListener(IPAddress.Any, p);
    listener.Server.ExclusiveAddressUse = true;
    listener.Start(200);
    Thread t = new Thread(Loop); t.IsBackground = true; t.Start();
  }
  static void Loop() {
    while (true) {
      try { TcpClient c = listener.AcceptTcpClient(); ThreadPool.QueueUserWorkItem(delegate { Handle(c); }); }
      catch (Exception) { Thread.Sleep(50); }
    }
  }
  // 공유기에 연결된 주소를 앞에 둔다
  public static string[] Addresses() {
    List<string> main = new List<string>(), rest = new List<string>();
    foreach (NetworkInterface n in NetworkInterface.GetAllNetworkInterfaces()) {
      if (n.OperationalStatus != OperationalStatus.Up || n.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
      IPInterfaceProperties ip = n.GetIPProperties(); bool gw = false;
      foreach (GatewayIPAddressInformation g in ip.GatewayAddresses) if (g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any)) gw = true;
      foreach (UnicastIPAddressInformation a in ip.UnicastAddresses) {
        if (a.Address.AddressFamily != AddressFamily.InterNetwork) continue;
        string s = a.Address.ToString(); if (s.StartsWith("169.254.")) continue;
        (gw ? main : rest).Add("http://" + s + ":" + port + "/");
      }
    }
    main.AddRange(rest); return main.ToArray();
  }
  static void Handle(TcpClient c) {
    using (c) try {
      c.ReceiveTimeout = 5000; c.SendTimeout = 10000;
      NetworkStream s = c.GetStream();
      byte[] buf = new byte[16384]; int n = 0, end = -1;
      while (end < 0 && n < buf.Length) {
        int r = s.Read(buf, n, buf.Length - n); if (r <= 0) return; n += r;
        for (int i = 3; i < n; i++) if (buf[i - 3] == 13 && buf[i - 2] == 10 && buf[i - 1] == 13 && buf[i] == 10) { end = i + 1; break; }
      }
      if (end < 0) return;
      string[] head = Encoding.ASCII.GetString(buf, 0, end).Split(new[] { "\r\n" }, StringSplitOptions.None);
      string[] first = head[0].Split(' '); if (first.Length < 2) return;
      string host = ""; int len = 0; bool app = false;
      for (int i = 1; i < head.Length; i++) {
        int j = head[i].IndexOf(':'); if (j < 0) continue;
        string k = head[i].Substring(0, j).Trim().ToLowerInvariant(), v = head[i].Substring(j + 1).Trim();
        if (k == "host") host = v; else if (k == "content-length") int.TryParse(v, out len); else if (k == "x-class") app = v == "1";
      }
      if (len < 0 || len > 400000) { Send(s, "413 Payload Too Large", "text/plain", new byte[0]); return; }
      byte[] body = new byte[len]; int got = Math.Min(len, n - end); Array.Copy(buf, end, body, 0, got);
      while (got < len) { int r = s.Read(body, got, len - got); if (r <= 0) return; got += r; }
      // 선생님 권한은 이 PC에서 localhost로 연 화면에만 준다
      bool teacher = IPAddress.IsLoopback(((IPEndPoint)c.Client.RemoteEndPoint).Address) && (host == "localhost:" + port || host == "127.0.0.1:" + port);
      string[] url = first[1].Split('?'); string path = url[0];
      if (first[0] == "GET" && (path == "/" || path == "/index.html")) { Send(s, "200 OK", "text/html; charset=utf-8", File.ReadAllBytes(page)); return; }
      if (first[0] == "GET" && path == "/api/state") { Json(s, State(teacher, Form(url.Length > 1 ? url[1] : ""))); return; }
      if (first[0] == "GET" && path == "/api/texts" && teacher) { Json(s, Texts()); return; }
      if (first[0] == "POST" && app) {
        Dictionary<string, string> f = Form(Encoding.UTF8.GetString(body));
        if (path == "/api/vote") { Vote(s, f); return; }
        if (path == "/api/submit") { Submit(s, f); return; }
        if (path == "/api/teacher") { if (!teacher) { Send(s, "403 Forbidden", "text/plain", new byte[0]); return; } Teacher(f); Json(s, "{\"ok\":true}"); return; }
      }
      Send(s, "404 Not Found", "text/plain", new byte[0]);
    } catch (Exception) { }
  }
  static Dictionary<string, string> Form(string q) {
    Dictionary<string, string> d = new Dictionary<string, string>();
    foreach (string p in q.Split('&')) { int i = p.IndexOf('='); if (i > 0) d[p.Substring(0, i)] = p.Substring(i + 1); }
    return d;
  }
  static string Get(Dictionary<string, string> f, string k) { string v; return f.TryGetValue(k, out v) ? v : ""; }
  static void NewCsv() { csv = Path.Combine(dir, DateTime.Now.ToString("yyyy-MM-dd_HHmmss") + ".csv"); }
  static string Clip(string t, int n) { t = Uri.UnescapeDataString(t); return t.Length > n ? t.Substring(0, n) : t; }
  static string Js(string t) {
    StringBuilder b = new StringBuilder("\"");
    foreach (char c in t) if (c == '"' || c == '\\') b.Append('\\').Append(c); else if (c < 32 || c == '<' || c == 0x2028 || c == 0x2029) b.Append("\\u").Append(((int)c).ToString("x4")); else b.Append(c);
    return b.Append('"').ToString();
  }
  static string Cell(string t) { if (t.Length > 0 && "=+-@\t".IndexOf(t[0]) >= 0) t = "'" + t; return "\"" + t.Replace("\"", "\"\"") + "\""; }
  // 받은 글은 창을 닫아도 남도록 바로 파일에 적는다
  static void Save() {
    StringBuilder b = new StringBuilder("시각,모둠,활동,질문,답\r\n");
    foreach (Note n in notes) foreach (string[] i in n.Items) b.Append(Cell(n.Time)).Append(',').Append(Cell(n.Who)).Append(',').Append(Cell(n.Title)).Append(',').Append(Cell(i[1])).Append(',').Append(Cell(i[2])).Append("\r\n");
    try { Directory.CreateDirectory(dir); File.WriteAllText(csv, b.ToString(), new UTF8Encoding(true)); } catch (Exception) { Console.WriteLine("  받은 글 파일을 저장하지 못했습니다. 엑셀에서 열어 두었다면 닫아 주세요."); }
  }
  static void Submit(NetworkStream s, Dictionary<string, string> f) {
    string c = Get(f, "c"), act = Get(f, "act");
    lock (Gate) {
      if (Get(f, "sid") != sid) { Json(s, "{\"ok\":false}"); return; }
      if (!CidRe.IsMatch(c) || !Regex.IsMatch(act, "^[a-z]{2,8}-[1-9]$") || (!seen.ContainsKey(c) && seen.Count >= 400)) { Send(s, "400 Bad Request", "text/plain", new byte[0]); return; }
      seen[c] = DateTime.UtcNow;
      Note n = new Note(); n.Cid = c; n.Act = act; n.Who = Clip(Get(f, "who"), 20); n.Title = Clip(Get(f, "title"), 60); n.Time = DateTime.Now.ToString("HH:mm"); n.Items = new List<string[]>();
      foreach (string row in Clip(Get(f, "d"), 200000).Split('\x1e')) { string[] p = row.Split('\x1f'); if (p.Length == 3 && n.Items.Count < 60) n.Items.Add(p); }
      int at = notes.FindIndex(delegate(Note x) { return x.Cid == c && x.Act == act; });
      if (at < 0 && notes.Count >= 4000) { Json(s, "{\"ok\":false}"); return; }
      n.Id = ++noteId; if (at < 0) notes.Add(n); else notes[at] = n;
      noteVer++; Save();
    }
    Json(s, "{\"ok\":true}");
  }
  static string Texts() {
    StringBuilder b = new StringBuilder("["); string sep = "";
    lock (Gate) foreach (Note n in notes) {
      b.Append(sep).Append("{\"id\":").Append(n.Id).Append(",\"act\":").Append(Js(n.Act)).Append(",\"who\":").Append(Js(n.Who)).Append(",\"title\":").Append(Js(n.Title)).Append(",\"time\":").Append(Js(n.Time)).Append(",\"items\":["); sep = ","; string q = "";
      foreach (string[] i in n.Items) { b.Append(q).Append('[').Append(Js(i[0])).Append(',').Append(Js(i[1])).Append(',').Append(Js(i[2])).Append(']'); q = ","; }
      b.Append("]}");
    }
    return b.Append(']').ToString();
  }
  static void Vote(NetworkStream s, Dictionary<string, string> f) {
    string c = Get(f, "c");
    lock (Gate) {
      if (Get(f, "sid") != sid) { Json(s, "{\"ok\":false}"); return; }
      if (!CidRe.IsMatch(c) || (!seen.ContainsKey(c) && seen.Count >= 400)) { Send(s, "400 Bad Request", "text/plain", new byte[0]); return; }
      seen[c] = DateTime.UtcNow;
      foreach (string item in Uri.UnescapeDataString(Get(f, "v")).Split(';')) {
        int i = item.IndexOf(':'); if (i < 1) continue;
        string k = item.Substring(0, i); if (!KeyRe.IsMatch(k)) continue;
        List<int> a = new List<int>();
        foreach (string x in item.Substring(i + 1).Split(',')) { int v; if (int.TryParse(x, out v) && v >= 0 && v < 100 && !a.Contains(v) && a.Count < 10) a.Add(v); }
        Dictionary<string, int[]> m;
        if (!votes.TryGetValue(k, out m)) { if (votes.Count >= 600) continue; votes[k] = m = new Dictionary<string, int[]>(); }
        if (a.Count == 0) m.Remove(c); else m[c] = a.ToArray();
      }
    }
    Json(s, "{\"ok\":true}");
  }
  static void Teacher(Dictionary<string, string> f) {
    string a = Get(f, "a"), v = Uri.UnescapeDataString(Get(f, "v"));
    lock (Gate) {
      if (a == "clear") foreach (string k in v.Split(',')) { if (!KeyRe.IsMatch(k)) continue; votes.Remove(k); int e; epochs.TryGetValue(k, out e); epochs[k] = e + 1; }
      else if (a == "go") { if (Regex.IsMatch(v, "^[a-z]{0,8}(-[0-9])?$")) cur = v; }
      else if (a == "props") { string k = Get(f, "k"), t = Get(f, "t"); if ((k == "visaP" || k == "fairP") && Regex.IsMatch(t, "^[A-Za-z0-9%._~!*'()-]*$")) props[k] = t; }
      else if (a == "new") { votes.Clear(); epochs.Clear(); props.Clear(); seen.Clear(); cur = ""; sid = NewId(); notes.Clear(); noteVer++; NewCsv(); }
      else if (a == "deltext") { int id; if (int.TryParse(v, out id) && notes.RemoveAll(delegate(Note x) { return x.Id == id; }) > 0) { noteVer++; Save(); } }
    }
  }
  static string State(bool teacher, Dictionary<string, string> f) {
    StringBuilder b = new StringBuilder();
    lock (Gate) {
      string c = Get(f, "c"); if (!teacher && CidRe.IsMatch(c) && (seen.ContainsKey(c) || seen.Count < 400)) seen[c] = DateTime.UtcNow;
      int on = 0; foreach (DateTime t in seen.Values) if ((DateTime.UtcNow - t).TotalSeconds < 10) on++;
      b.Append("{\"sid\":\"").Append(sid).Append("\",\"teacher\":").Append(teacher ? "true" : "false").Append(",\"n\":").Append(on).Append(",\"cur\":\"").Append(cur).Append("\",\"z\":{");
      string sep = ""; foreach (KeyValuePair<string, int> e in epochs) { b.Append(sep).Append('"').Append(e.Key).Append("\":").Append(e.Value); sep = ","; }
      b.Append("},\"props\":{"); sep = "";
      foreach (KeyValuePair<string, string> e in props) { b.Append(sep).Append('"').Append(e.Key).Append("\":\"").Append(e.Value).Append('"'); sep = ","; }
      b.Append('}');
      if (teacher) {
        b.Append(",\"wv\":").Append(noteVer);
        b.Append(",\"urls\":["); sep = ""; foreach (string u in Addresses()) { b.Append(sep).Append('"').Append(u).Append('"'); sep = ","; }
        b.Append("],\"t\":{"); sep = "";
        foreach (KeyValuePair<string, Dictionary<string, int[]>> e in votes) {
          SortedDictionary<int, int> sum = new SortedDictionary<int, int>();
          foreach (int[] a in e.Value.Values) foreach (int i in a) { int x; sum.TryGetValue(i, out x); sum[i] = x + 1; }
          b.Append(sep).Append('"').Append(e.Key).Append("\":{"); sep = ","; string q = "";
          foreach (KeyValuePair<int, int> x in sum) { b.Append(q).Append('"').Append(x.Key).Append("\":").Append(x.Value); q = ","; }
          b.Append('}');
        }
        b.Append('}');
      }
    }
    return b.Append('}').ToString();
  }
  static void Json(NetworkStream s, string t) { Send(s, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(t)); }
  static void Send(NetworkStream s, string status, string type, byte[] body) {
    byte[] h = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nContent-Type: " + type + "\r\nContent-Length: " + body.Length + "\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n");
    s.Write(h, 0, h.Length); s.Write(body, 0, body.Length); s.Flush();
  }
}
'@
$page = Join-Path $PSScriptRoot 'index.html'
if (-not (Test-Path -LiteralPath $page)) { Write-Host 'index.html 파일이 이 파일과 같은 폴더에 있어야 합니다.' -ForegroundColor Red; exit 1 }
$ok = $false
foreach ($p in $Port..($Port + 9)) { try { [ClassServer]::Start($p, $page, (Join-Path $PSScriptRoot '받은 글')); $ok = $true; break } catch { } }
if (-not $ok) { Write-Host '서버를 켤 수 없습니다. 이미 열린 서버 창이 있는지 확인해 주세요.' -ForegroundColor Red; exit 1 }
Write-Host ''
Write-Host '  AI 윤리 체험관 실시간 투표가 켜졌습니다.' -ForegroundColor Green
Write-Host "  선생님 화면: http://localhost:$p/"
foreach ($u in [ClassServer]::Addresses()) { Write-Host "  학생 접속 주소: $u" -ForegroundColor Yellow }
Write-Host ''
Write-Host '  수업이 끝날 때까지 이 창을 닫지 마세요. 닫으면 투표가 꺼집니다.'
Write-Host '  학생이 보낸 글은 이 폴더의 [받은 글] 폴더에 저장됩니다.'
if (-not $NoBrowser) { Start-Process "http://localhost:$p/" }
while ($true) { Start-Sleep -Seconds 3600 }
