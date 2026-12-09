import Foundation

/// HTML for the pages phones and other computers see. Everything is inline
/// (the content security policy blocks outside resources).
package enum SharePages {
    private static let style = """
    :root{color-scheme:light dark;--accent:#2f7d4f}
    *{box-sizing:border-box}
    body{font:16px -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;margin:0;padding:24px;max-width:640px;margin:auto}
    h1{font-size:22px;margin:0 0 4px}
    p.sub{margin:0 0 20px;opacity:.7}
    .card{border:1px solid rgba(128,128,128,.3);border-radius:12px;padding:16px;margin-bottom:16px}
    button,.button{display:inline-block;background:var(--accent);color:#fff;border:0;border-radius:8px;padding:12px 18px;font-size:16px;text-decoration:none;cursor:pointer}
    input[type=password]{width:100%;padding:12px;font-size:16px;border-radius:8px;border:1px solid rgba(128,128,128,.5);margin:8px 0 12px}
    ul{list-style:none;padding:0;margin:0}
    li{display:flex;justify-content:space-between;gap:12px;padding:10px 0;border-top:1px solid rgba(128,128,128,.2)}
    li:first-child{border-top:0}
    li a{color:inherit;word-break:break-all}
    .meta{opacity:.6;white-space:nowrap;font-size:14px}
    #status{margin-top:12px;font-size:14px}
    .error{color:#c0392b}
    """

    private static func page(title: String, body: String) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="robots" content="noindex">
        <title>\(HTML.escape(title))</title><style>\(style)</style></head>
        <body>\(body)</body></html>
        """
    }

    package static func message(title: String, detail: String) -> String {
        page(title: title, body: "<h1>\(HTML.escape(title))</h1><p class=\"sub\">\(HTML.escape(detail))</p>")
    }

    package static func drop(macName: String, files: [(name: String, size: Int64, modified: Date)]) -> String {
        let rows: String
        if files.isEmpty {
            rows = "<p class=\"sub\">Nothing here yet.</p>"
        } else {
            rows = "<ul>" + files.map { file in
                let href = "/drop/files/" + (file.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? "")
                return "<li><a href=\"\(HTML.escape(href))\">\(HTML.escape(file.name))</a><span class=\"meta\">\(HTML.escape(HTML.byteCount(file.size)))</span></li>"
            }.joined() + "</ul>"
        }
        let body = """
        <h1>Camp Share</h1>
        <p class="sub">Drop folder on \(HTML.escape(macName))</p>
        <div class="card">
          <label class="button" for="pick">Send files to this Mac</label>
          <input id="pick" type="file" multiple hidden>
          <div id="status"></div>
        </div>
        <div class="card"><strong>Files on the Mac</strong>\(rows)</div>
        <script>
        const pick=document.getElementById('pick'),status=document.getElementById('status');
        pick.addEventListener('change',async()=>{
          const files=[...pick.files];
          for(let i=0;i<files.length;i++){
            const f=files[i];
            try{await send(f,i+1,files.length)}catch(e){status.innerHTML='';const p=document.createElement('p');p.className='error';p.textContent=f.name+': '+e.message;status.append(p);return}
          }
          location.reload();
        });
        function send(file,n,total){return new Promise((ok,fail)=>{
          const x=new XMLHttpRequest();
          x.open('PUT','/drop/upload?name='+encodeURIComponent(file.name));
          x.setRequestHeader('X-Camp-Share','1');
          x.upload.onprogress=e=>{if(e.lengthComputable)status.textContent='Sending '+n+' of '+total+': '+Math.round(e.loaded*100/e.total)+'%'};
          x.onload=()=>x.status===201?ok():fail(new Error(x.responseText||('HTTP '+x.status)));
          x.onerror=()=>fail(new Error('The connection to the Mac dropped.'));
          x.send(file);
        })}
        </script>
        """
        return page(title: "Camp Share", body: body)
    }

    package static func link(_ link: ShareLink, size: Int64, wrongPassword: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var details = "\(HTML.byteCount(size)) · available until \(formatter.string(from: link.expires))"
        if let remaining = link.remainingDownloads {
            details += " · \(remaining) download\(remaining == 1 ? "" : "s") left"
        }
        var form = "<form method=\"post\" action=\"/s/\(HTML.escape(link.id))/download\">"
        if link.requiresPassword {
            form += "<label for=\"pw\">Password</label><input id=\"pw\" name=\"password\" type=\"password\" autocomplete=\"off\" required autofocus>"
            if wrongPassword { form += "<p class=\"error\">That password is not right.</p>" }
        }
        form += "<button type=\"submit\">Download</button></form>"
        let body = """
        <h1>\(HTML.escape(link.name))</h1>
        <p class="sub">\(HTML.escape(details))</p>
        <div class="card">\(form)</div>
        """
        return page(title: link.name, body: body)
    }
}
