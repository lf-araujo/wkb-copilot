## GitHub Copilot ghost completion -- a wkbenchless extension.
##
## Talks to the standalone `copilot-language-server` binary over JSON-RPC/LSP
## (NO npm/Node -- just the binary on PATH; get it from GitHub's
## copilot-language-server releases, or point gCopilotCmd at it). Reuses the
## editor's own LSP client (wkblsp, via wkbcore).
##
## Commands (M-x):
##   copilot-login    -- device-code sign in (shows a URL + code)
##   copilot-status   -- check auth status
##   copilot-suggest  -- ask for a suggestion at the cursor (M-\ ); shown in Help
##   copilot-accept   -- insert the last suggestion at the cursor
##   copilot-signout  -- sign out
##
## Ghost suggestions as you type: after a pause in typing (gCopilotDelay), the
## buffer goes to the server and the request is left running -- typing never
## waits for it. The reply arrives on the editor's tick and is shown greyed
## after the cursor (Tab accepts) only if nothing changed meanwhile. Only the
## part not yet typed is shown: the server's text replaces its `range`, which
## starts where the word began. No suggestions on a line that is only a
## comment; a code line with a trailing comment still gets them.

import wkbcore
import std/[json, strutils, os, times]

var
  gCopilotCmd* = "copilot-language-server --stdio"   ## edit if the binary is elsewhere
  gCopilotDelay* = 0.3                               ## seconds of no typing before asking
  cop: LspClient                                     ## the running server, or nil
  gSuggestion: string                                ## the shown suggestion (the untyped part)
  editSerial = 0               ## bumps on every edit: a reply for an older one is dropped
  editedAt = 0.0               ## when the last edit happened (0 = no request due)
  inFlight = -1                ## id of the inlineCompletion request waiting for a reply
  inFlightAt = 0.0
  asked: tuple[serial, line, col: int]   ## the state that request was made for

proc pick(n: JsonNode; keys: varargs[string]): string =
  ## First present, non-empty string among `keys` in object `n`.
  if n == nil or n.kind != JObject: return ""
  for k in keys:
    let v = n{k}
    if v != nil and v.kind == JString and v.getStr.len > 0: return v.getStr
  ""

proc copilotCmd(): string =
  ## The command to launch copilot-language-server. If it's on PATH (including
  ## a snap, whose /snap/bin entry is a symlink to /usr/bin/snap), keep the
  ## bare name so the shell resolves it correctly -- resolving the symlink to
  ## /usr/bin/snap would drop the app name and break the snap. Only fall back
  ## to an explicit path when it's not on PATH at all.
  let name = gCopilotCmd.splitWhitespace()[0]
  if findExe(name).len > 0: return gCopilotCmd
  for dir in [getHomeDir() / ".emacs.d" / ".cache" / "copilot" / "bin",
              getHomeDir() / ".npm-global" / "bin",
              getHomeDir() / ".local" / "bin",
              getHomeDir() / "bin"]:
    let cand = dir / name
    if fileExists(cand): return cand & " --stdio"
  ""

proc ensureCop(app: var App): bool =
  if cop != nil and cop.initialized: return true
  let root = uriOf(if app.filePath.len > 0: parentDir(app.filePath) else: getCurrentDir())
  let cmd = copilotCmd()
  if cmd.len == 0:
    app.msg = "copilot: couldn't find copilot-language-server (install it or add it to PATH)"
    return false
  cop = startLsp(cmd, root, %*{
    "editorInfo": {"name": "wkbenchless", "version": "0.1"},
    "editorPluginInfo": {"name": "wkbenchless-copilot", "version": "0.1"}})
  if cop == nil or not cop.initialized:
    app.msg = "copilot: couldn't start '" & cmd.splitWhitespace()[0] & "'"
    return false
  true

proc copilotLogin(app: var App) =
  ## Sign in to GitHub Copilot: shows a URL and a code in the Help pane;
  ## open the URL, enter the code, then check with copilot-status.
  if not ensureCop(app): return
  let resp = cop.request("signIn", %*{})
  let r = if resp != nil: resp{"result"} else: nil
  let status = pick(r, "status")
  if status in ["AlreadySignedIn", "OK", "MaybeOk"]:
    app.msg = "copilot: already signed in" & (let u = pick(r, "user"); (if u.len > 0: " as " & u else: ""))
    return
  let code = pick(r, "userCode", "user_code")
  let url = pick(r, "verificationUri", "verificationUrl", "verification_uri")
  if code.len == 0 or url.len == 0:
    app.help.setText("Copilot sign-in -- unrecognised response:\n\n" &
                     (if resp != nil: resp.pretty else: "(no response)"))
    app.msg = "copilot: sign-in response not understood (see Help pane)"
    return
  app.help.setText("GitHub Copilot -- device sign in\n\n" &
    "  1. Open:       " & url & "\n" &
    "  2. Enter code: " & code & "\n\n" &
    "Authorise in the browser, then run  M-x copilot-status  to confirm.")
  app.msg = "copilot: open " & url & "  code " & code

proc copilotStatus(app: var App) =
  ## Show whether Copilot is signed in, and as whom.
  if cop == nil: (app.msg = "copilot: not started -- M-x copilot-login"; return)
  let resp = cop.request("checkStatus", %*{"options": {"localChecksOnly": false}})
  let r = if resp != nil: resp{"result"} else: nil
  let status = pick(r, "status")
  let user = pick(r, "user")
  app.msg = "copilot: " & (if status.len > 0: status else: "unknown") &
            (if user.len > 0: " (" & user & ")" else: "")

proc copilotSignout(app: var App) =
  ## Sign out of GitHub Copilot.
  if cop == nil: (app.msg = "copilot: not started"; return)
  discard cop.request("signOut", %*{})
  app.msg = "copilot: signed out"

proc suggestionOf(r: JsonNode; lineText: string; col: int): string =
  ## The part of the first suggestion not yet typed. A server's text replaces
  ## its `range`, which starts where the word began: typing "sou" for
  ## "source(" gives text "source(" from the word's start, so the ghost is
  ## "rce(" -- not "source(" again after the cursor. "" when there is nothing,
  ## or the text does not continue what is typed. Tolerates the several result
  ## shapes servers return (inlineCompletion / getCompletions).
  if r == nil: return ""
  let items = if r.kind == JArray: r
              elif r.kind == JObject and r{"items"} != nil: r{"items"}
              elif r.kind == JObject and r{"completions"} != nil: r{"completions"}
              else: newJArray()
  if items.kind != JArray or items.len == 0: return ""
  let it = items[0]
  var text = pick(it, "insertText", "text", "displayText")
  if text.len == 0:
    let ins = it{"insertText"}
    if ins != nil and ins.kind == JObject: text = pick(ins, "value")
  if text.len == 0: return ""
  var start = col
  let rng = it{"range"}
  if rng != nil and rng.kind == JObject and rng{"start", "character"} != nil:
    start = clamp(rng{"start", "character"}.getInt, 0, col)
  let typed = if col <= lineText.len: lineText[start ..< col] else: ""
  if text.startsWith(typed): text[typed.len .. ^1] else: ""

proc commentStarts(lang: string): seq[string] =
  ## How a full-line comment begins in `lang` (the buffer's language).
  case lang.toLowerAscii
  of "c", "cpp", "c++", "java", "javascript", "js", "typescript", "ts", "go",
     "rust", "zig", "swift", "kotlin", "scala", "csharp", "cs", "dart": @["//"]
  of "sql", "lua", "haskell", "elm": @["--"]
  of "lisp", "scheme", "clojure", "elisp", "emacs-lisp", "racket": @[";"]
  of "latex", "tex", "matlab", "octave": @["%"]
  else: @["#"]                 # R, Python, Julia, shell, Nim, YAML, org, ...

proc onCommentLine(app: App): bool =
  ## The cursor's line holds only a comment (org's #+keywords are not one).
  let line = app.ed.getLineText(app.ed.currentLine).strip(trailing = false)
  if app.docLang == "org" and line.startsWith("#+"): return false
  for c in commentStarts(app.docLang):
    if line.startsWith(c): return true

proc copilotSuggest(app: var App) =
  ## Ask Copilot for a completion at the cursor now; it shows as grey ghost
  ## text (Tab inserts it). Suggestions also come by themselves when you
  ## pause typing.
  if not ensureCop(app): return
  if app.filePath.len == 0: (app.msg = "copilot: save the file first"; return)
  let uri = uriOf(app.filePath)
  let lang = if app.docLang.len > 0: app.docLang else: "plaintext"
  cop.syncDoc(uri, lang, app.ed.fullText())
  let resp = cop.request("textDocument/inlineCompletion", %*{
    "textDocument": {"uri": uri},
    "position": {"line": app.ed.currentLine, "character": app.ed.currentCol},
    "context": {"triggerKind": 2}})       # 2 = Automatic
  let sug = suggestionOf(if resp != nil: resp{"result"} else: nil,
                         app.ed.getLineText(app.ed.currentLine), app.ed.currentCol)
  if sug.len == 0: (app.msg = "copilot: no suggestion here"; return)
  gSuggestion = sug
  app.setGhostText(sug)                     # greyed inline after the cursor
  app.msg = "copilot: suggestion ready -- Tab / M-x ghost-accept inserts it"

proc copilotEdited*(app: var App) =
  ## After an edit: the shown suggestion is stale, and a new request is due
  ## once typing pauses (copilotTick). Nothing here talks to the server.
  inc editSerial
  if gSuggestion.len > 0:
    gSuggestion = ""
    app.setGhostText("")
  editedAt = epochTime()

proc copilotTick*(app: var App) =
  ## Every editor tick: take a reply if one came (show it only if nothing
  ## changed since the request), and send the next request once typing paused.
  if cop != nil and inFlight >= 0:
    for m in cop.poll():
      if m{"id"} != nil and m{"id"}.kind == JInt and m{"id"}.getInt == inFlight:
        inFlight = -1
        if asked == (editSerial, app.ed.currentLine.int, app.ed.currentCol.int):
          let sug = suggestionOf(m{"result"}, app.ed.getLineText(app.ed.currentLine),
                                 app.ed.currentCol)
          gSuggestion = sug
          app.setGhostText(sug)
    if inFlight >= 0 and epochTime() - inFlightAt > 10.0:
      inFlight = -1                            # a reply that never came
  if editedAt == 0.0 or inFlight >= 0 or epochTime() - editedAt < gCopilotDelay:
    return
  editedAt = 0.0
  if app.filePath.len == 0 or onCommentLine(app): return
  if not ensureCop(app): return
  let uri = uriOf(app.filePath)
  let lang = if app.docLang.len > 0: app.docLang else: "plaintext"
  cop.syncDoc(uri, lang, app.ed.fullText())
  inFlight = cop.sendRequest("textDocument/inlineCompletion", %*{
    "textDocument": {"uri": uri},
    "position": {"line": app.ed.currentLine, "character": app.ed.currentCol},
    "context": {"triggerKind": 2}})       # 2 = Automatic
  inFlightAt = epochTime()
  asked = (editSerial, app.ed.currentLine.int, app.ed.currentCol.int)

proc copilotAccept(app: var App) =
  ## Insert the Copilot suggestion that is showing.
  if gSuggestion.len == 0: (app.msg = "copilot: no pending suggestion"; return)
  app.ed.insertText(gSuggestion)
  app.ed.markChanged()
  app.msg = "copilot: inserted suggestion"
  gSuggestion = ""
  app.setGhostText("")

proc extend*(app: var App) =
  # Let a COPILOT_LANGUAGE_SERVER / WKB_COPILOT_CMD env override the binary path.
  let envCmd = getEnv("WKB_COPILOT_CMD", getEnv("COPILOT_LANGUAGE_SERVER"))
  if envCmd.len > 0: gCopilotCmd = envCmd
  # The language server the Emacs copilot package installs, when it is there.
  if dirExists(expandTilde("~/.emacs.d/.cache/copilot/bin")):
    addExecPath("~/.emacs.d/.cache/copilot/bin")
  defcommand("copilot-login", "Copilot: sign in (device code)", copilotLogin)
  defcommand("copilot-status", "Copilot: check auth status", copilotStatus)
  defcommand("copilot-signout", "Copilot: sign out", copilotSignout)
  defcommand("copilot-suggest", "Copilot: suggest at cursor", copilotSuggest)
  defcommand("copilot-accept", "Copilot: insert the last suggestion", copilotAccept)
  bindkey("M-\\", "copilot-suggest")
  # Ghost suggestions as you type: an edit only marks one due; the request is
  # sent after a pause and its reply picked up on the tick -- never waited for.
  addHook("after-edit", proc(a: var App) = copilotEdited(a))
  addHook("tick", proc(a: var App) = copilotTick(a))
