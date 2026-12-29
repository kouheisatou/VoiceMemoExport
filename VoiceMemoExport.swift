import AppKit
import AVFoundation
import Speech
import SQLite3

let fm = FileManager.default
let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings")

func problem(_ message:String) -> NSError { NSError(domain:"VoiceMemoExport",code:1,userInfo:[NSLocalizedDescriptionKey:message]) }

struct Memo { var title:String?; var date:Date?; var deleted:Bool }
func catalog(_ folder:URL) throws -> [String:Memo] {
    let path = folder.appendingPathComponent("CloudRecordings.db").path
    guard fm.fileExists(atPath:path) else { return [:] }
    var db:OpaquePointer?, stmt:OpaquePointer?
    defer { sqlite3_finalize(stmt); sqlite3_close(db) }
    guard sqlite3_open_v2(path,&db,SQLITE_OPEN_READONLY,nil)==SQLITE_OK,
          sqlite3_prepare_v2(db,"SELECT * FROM ZCLOUDRECORDING",-1,&stmt,nil)==SQLITE_OK else { throw problem("録音データベースを読み取れません。") }
    var columns = [String:Int32](), result = [String:Memo]()
    for i in 0..<sqlite3_column_count(stmt) { columns[String(cString:sqlite3_column_name(stmt,i))] = i }
    func string(_ name:String) -> String? {
        guard let i=columns[name], sqlite3_column_type(stmt,i)==SQLITE_TEXT, let p=sqlite3_column_text(stmt,i) else {return nil}
        let s=String(cString:p)
        return s.isEmpty ? nil : s
    }
    func number(_ name:String)->Double? {
        guard let i=columns[name],sqlite3_column_type(stmt,i) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt,i)
    }
    while true {
        let status=sqlite3_step(stmt)
        if status==SQLITE_DONE {break}
        guard status==SQLITE_ROW else {throw problem("録音情報の読み込みに失敗しました。")}
        guard let path=string("ZPATH") else {continue}
        let title=string("ZENCRYPTEDTITLE") ?? string("ZCUSTOMLABEL") ?? string("ZTITLE")
        let deleted=["ZDELETEDATE","ZTRASHEDDATE","ZMARKEDFORDELETION"].contains { (number($0) ?? 0) > 0 }
        result[URL(fileURLWithPath:path.removingPercentEncoding ?? path).lastPathComponent]=Memo(title:title,date:number("ZDATE").map {Date(timeIntervalSinceReferenceDate:$0)},deleted:deleted)
    }
    return result
}

func embedded(_ data:Data)->String? {
    var offset=0
    while let r=data.range(of:Data("tsrp".utf8),in:offset..<data.count) {
        offset=r.upperBound
        let start=r.lowerBound-4
        guard start>=0 else {continue}
        let end=start+data[start..<r.lowerBound].reduce(0){$0*256+Int($1)}
        guard end>offset,end<=data.count,let a=data[offset..<min(end,offset+64)].firstIndex(of:123),
              let b=data[a..<end].lastIndex(of:125),
              let obj=(try? JSONSerialization.jsonObject(with:data[a...b])) as? [String:Any],
              let value=obj["attributedString"] else {continue}
        let runs=(value as? [String:Any])?["runs"] as? [Any] ?? (value as? [Any]) ?? [value]
        let text=runs.compactMap{$0 as? String}.joined().trimmingCharacters(in:.whitespacesAndNewlines)
        if !text.isEmpty {return text}
    }
    return nil
}
func movieDate(_ data:Data)->Date? {
    guard let i=data.range(of:Data("mvhd".utf8))?.upperBound,i+12<=data.count,data[i]<=1 else {return nil}
    let seconds=data[(i+4)..<(i+(data[i]==1 ? 12 : 8))].reduce(0.0){$0*256+Double($1)}-2082844800
    return seconds>0 && seconds<4102444800 ? Date(timeIntervalSince1970:seconds) : nil
}
    func recognize(_ url:URL) async throws -> String {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ja-JP")) else {
            throw NSError(domain:"Unsupported language or device", code:1)
        }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let file = try AVAudioFile(forReading: url)
        let reader = Task {
            var text = ""
            for try await result in module.results {
                if result.isFinal { text += String(result.text.characters) }
            }
            return text
        }
        _ = try await analyzer.analyzeSequence(from: file)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await reader.value.trimmingCharacters(in:.whitespacesAndNewlines)
    }

func exists(_ u:URL)->Bool { (try? fm.attributesOfItem(atPath:u.path)) != nil }
func regular(_ u:URL)->Bool { (try? fm.attributesOfItem(atPath:u.path)[.type] as? FileAttributeType) == .typeRegular }
func list(_ folder:URL)throws->[URL]{
    try fm.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil,options:.skipsHiddenFiles).filter{["m4a","qta"].contains($0.pathExtension.lowercased()) && regular($0)}.sorted{$0.path<$1.path}
}
func export(_ src:URL,_ memo:Memo?,_ out:URL) async throws -> [String] {
    let data=try Data(contentsOf:src,options:.mappedIfSafe)
    guard !data.isEmpty else {throw problem("空のファイルです")}
    let quick=movieDate(data)
    let attrs=try fm.attributesOfItem(atPath:src.path)
    guard let date=memo?.date ?? quick ?? (attrs[.creationDate] as? Date) else {throw problem("日時不明")}
    let basis=memo?.date != nil ? "ZDATE" : quick != nil ? "QuickTime" : "ファイル作成日（推定）"
    let base=(memo?.title ?? src.deletingPathExtension().lastPathComponent)
        .replacingOccurrences(of:"/",with:"／").replacingOccurrences(of:":",with:"：")
        .replacingOccurrences(of:"\0",with:"_")
    var index=1
    var audio:URL, txt:URL
    func save(_ target:URL,_ copy:Bool,_ text:String="")throws{
        let stage=out.appendingPathComponent("."+UUID().uuidString)
        defer {try? fm.removeItem(at:stage)}
        if copy {
            try fm.copyItem(at:src,to:stage)
            guard regular(stage),fm.contentsEqual(atPath:stage.path,andPath:src.path) else {throw problem("録音が変更されました")}
        } else {try Data((text+"\n").utf8).write(to:stage,options:.withoutOverwriting)}
        try fm.setAttributes([.posixPermissions:0o600,.creationDate:date,.modificationDate:date],ofItemAtPath:stage.path)
        try fm.moveItem(at:stage,to:target)
    }
    while true {
        let suffix=index==1 ? "" : " (\(index))"
        var prefix=base
        while (prefix+suffix+"."+src.pathExtension).utf8.count>255 {prefix.removeLast()}
        guard !prefix.isEmpty else {throw problem("タイトルが長すぎます")}
        let stem=prefix+suffix
        audio=out.appendingPathComponent(stem+"."+src.pathExtension)
        txt=out.appendingPathComponent(stem+".txt")
        if !exists(audio) && !exists(txt) {try save(audio,true); break}
        if regular(audio), let created=(try? fm.attributesOfItem(atPath:audio.path))?[.creationDate] as? Date,
           abs(created.timeIntervalSince(date)) < 1 && (!exists(txt) || regular(txt)) && fm.contentsEqual(atPath:src.path,andPath:audio.path) {break}
        index+=1
    }
    let row=[audio.lastPathComponent,ISO8601DateFormatter().string(from:date),basis]
    if exists(txt) {
        guard let n=try fm.attributesOfItem(atPath:txt.path)[.size] as? NSNumber,n.intValue>0 else {throw problem("既存の空テキストを保護しました")}
        return row+["既存"]
    }
    do {
        let existing=embedded(data)
        let words:String
        if let existing {words=existing} else {words=try await recognize(audio)}
        guard !words.isEmpty else {throw problem("音声を認識できませんでした")}
        try save(txt,false,words)
        return row+[existing==nil ? "音声認識" : "埋め込み"]
    } catch {return row+["未取得 "+error.localizedDescription]}
}

@MainActor func alert(_ title:String,_ body:String,_ buttons:[String])->Int {
    let a=NSAlert(); a.messageText=title; a.informativeText=body
    for b in buttons {a.addButton(withTitle:b)}
    NSApp.activate(ignoringOtherApps:true)
    return a.runModal().rawValue-1000
}
@main struct App {
    #if TEST
    @MainActor static func main() async {await run()}
#else
    @MainActor static func main() {
        let app=NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            await run()
            app.terminate(nil)
        }
        app.run()
    }
#endif
    @MainActor static func run() async {
#if TEST
        let input=URL(fileURLWithPath:"build/input"), out=URL(fileURLWithPath:"build/test-output")
        do {
            try fm.createDirectory(at:out,withIntermediateDirectories:true)
            let rows=try catalog(input)
            for u in try list(input) {print(try await export(u,rows[u.lastPathComponent],out))}
        } catch { print(error);exit(1) }
#else
        let savePanel=NSOpenPanel()
        savePanel.title="ボイスメモの保存先"
        savePanel.message="音声、文字起こし、処理記録を保存するフォルダを選んでください。"
        savePanel.prompt="ここに保存"
        savePanel.canChooseDirectories=true
        savePanel.canChooseFiles=false
        savePanel.canCreateDirectories=true
        NSApp.activate(ignoringOtherApps:true)
        guard savePanel.runModal() == .OK, let destination=savePanel.url?.resolvingSymlinksInPath() else {return}
        let choice=alert("ボイスメモを書き出す","保存先  "+destination.path+"\n\n既存の文字起こしがない場合はMacで日本語を認識します。初回は言語モデルのダウンロードが必要な場合があります。",["ボイスメモから一括保存","フォルダを選ぶ","キャンセル"])
        guard choice==0 || choice==1 else {return}
        var source=library
        if choice==1 {
            let picker=NSOpenPanel(); picker.canChooseFiles=false; picker.canChooseDirectories=true
            picker.prompt="このフォルダから保存"
            guard picker.runModal() == .OK,let u=picker.url else {return}
            source=u
        }
        let files:[URL], rows:[String:Memo]
        do {
            files=try list(source)
            rows=try catalog(source)
        } catch {
            let msg=choice==0 ? "システム設定 → プライバシーとセキュリティ → フルディスクアクセスで、VoiceMemoExport.app だけを追加し、アプリを開き直してください。ターミナルへの許可は不要です。":"読み取り可能なフォルダを選んでください。"
            if alert("録音を読み込めません",msg+"\n\n"+error.localizedDescription,choice==0 ? ["設定を開く","閉じる"]:["閉じる"])==0 && choice==0 {
                NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
            }
            return
        }
        let active=files.filter{rows[$0.lastPathComponent]?.deleted != true}
        if active.isEmpty {_ = alert("録音が見つかりません","フォルダ直下の .m4a と .qta が対象です。",["閉じる"]); return}
        do {
            guard !exists(destination) || (try? fm.attributesOfItem(atPath:destination.path)[.type] as? FileAttributeType) == .typeDirectory,
                source.resolvingSymlinksInPath().path != destination.path,
                destination.path != library.path, !destination.path.hasPrefix(library.path+"/") else { throw problem("保存先が不正です") }

            let w=NSWindow(contentRect:NSRect(x:0,y:0,width:440,height:90),styleMask:[.titled],backing:.buffered,defer:false)
            let label=NSTextField(labelWithString:""); label.frame=NSRect(x:20,y:28,width:400,height:28); label.lineBreakMode = .byTruncatingMiddle
            w.contentView?.addSubview(label); w.center(); w.makeKeyAndOrderFront(nil)
            var log="元ファイル,保存名,録音日時UTC,日時の根拠,文字起こし\n",failed=0
            for (i,u) in active.enumerated(){
                w.title="保存中  \(i+1) / \(active.count)"; label.stringValue=u.lastPathComponent
                let row:[String]
                do {row=try await export(u,rows[u.lastPathComponent],destination)}
                catch {row=["","","","未取得 "+error.localizedDescription]}
                if row.last?.hasPrefix("未取得")==true {failed+=1}
                log+=([u.lastPathComponent]+row).map{field in
                    let prefix=field.first.map{"=+-@".contains($0)}==true ? "'" : ""
                    return "\""+prefix+field.replacingOccurrences(of:"\"",with:"\"\"")+"\""
                }.joined(separator:",")+"\n"
            }
            w.orderOut(nil)
            try Data(("\u{feff}"+log).utf8).write(to:destination.appendingPathComponent("export-"+UUID().uuidString+".csv"),options:.withoutOverwriting)
            if alert("書き出し結果","音声とテキスト  \(active.count-failed)件\n未取得・失敗  \(failed)件\n詳細は保存先のCSVで確認できます。",["保存先を開く","閉じる"])==0 {NSWorkspace.shared.open(destination)}
        } catch {_ = alert("保存エラー",error.localizedDescription,["閉じる"])}
#endif
    }
}
