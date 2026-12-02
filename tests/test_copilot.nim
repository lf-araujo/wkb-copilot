## test_copilot -- what the ghost shows, without a server: only the part of a
## suggestion not yet typed, and no suggestions on a full-line comment.
##   nim c -r --hints:off tests/test_copilot.nim   (from the editor's tester)
import std/json
include "../copilot.nim"

block typed_prefix_is_not_repeated:
  # typing "sou" for source(): the server's text starts where the word began
  let r = %*{"items": [{"insertText": "source(\"setup.R\")",
                        "range": {"start": {"line": 0, "character": 0},
                                  "end": {"line": 0, "character": 3}}}]}
  doAssert suggestionOf(r, "sou", 3) == "rce(\"setup.R\")", suggestionOf(r, "sou", 3)

block mid_line:
  let r = %*{"items": [{"insertText": "mean(x)",
                        "range": {"start": {"line": 4, "character": 5},
                                  "end": {"line": 4, "character": 7}}}]}
  doAssert suggestionOf(r, "y <- me", 7) == "an(x)"

block no_range_means_insert_at_cursor:
  doAssert suggestionOf(%*[{"insertText": "(2 + 2)"}], "sum", 3) == "(2 + 2)"

block text_that_does_not_continue_the_typing_is_dropped:
  let r = %*{"items": [{"insertText": "library(x)",
                        "range": {"start": {"line": 0, "character": 0},
                                  "end": {"line": 0, "character": 3}}}]}
  doAssert suggestionOf(r, "sou", 3) == ""

block empty_results:
  doAssert suggestionOf(nil, "x", 1) == ""
  doAssert suggestionOf(%*{"items": []}, "x", 1) == ""

block comment_lines:
  var app = App()
  app.docLang = "r"
  app.ed.setText("# sum 2 + 2\nx <- 1  # inline\n")
  app.ed.gotoLine(1, 5)
  doAssert onCommentLine(app), "a full-line comment: no suggestion"
  app.ed.gotoLine(2, 3)
  doAssert not onCommentLine(app), "code with a trailing comment still suggests"
  app.docLang = "org"
  app.ed.setText("#+begin_src r\n")
  app.ed.gotoLine(1, 3)
  doAssert not onCommentLine(app), "an org #+keyword is not a comment"
  app.docLang = "javascript"
  app.ed.setText("  // note\n")
  app.ed.gotoLine(1, 4)
  doAssert onCommentLine(app)
echo "copilot ok"
