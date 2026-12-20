from pathlib import Path
import subprocess,tempfile
s=(Path(__file__).resolve().parents[1]/'src/Switcher.swift').read_text()
with tempfile.TemporaryDirectory() as d:
    p=Path(d)/'check.swift'
    p.write_text('import Foundation\nlet support = FileManager.default.temporaryDirectory\n'+s[s.index('enum LoginBrowser:'):s.index('final class Model:')]+'''
struct Example {
    let prefs=UserDefaults.standard
    var choices=["2":"safari","3":"yandex","4":"chrome","5":"testing"]
    var limited:Set<Int>=[3]
'''+s[s.index('    func browser(_ id:'):s.index('    func choose(_ b:')]+'''
}
var model=Example()
for b in LoginBrowser.allCases {
    model.choices["3"]=b.rawValue
    precondition(model.browser(3)==b)
    precondition(model.browser(2) == .safari)
    precondition(model.browser(4) == .chrome)
}
print("Browser selection OK")
''')
    subprocess.run(['swift',str(p)],check=True)
assert 'model.browser(id) == b' in s and 'if selected { model.choose(b,id) }' in s
assert '.disabled(!installed)' in s and 'let installed = b.available' in s
assert 'try worker.send(link ? "link":"poll",webURL,c,browser:selectedBrowser)' in s
assert 'let selectedBrowser=browser(id)' in s
