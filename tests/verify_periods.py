from pathlib import Path
import subprocess,tempfile
s=(Path(__file__).resolve().parents[1]/'src/Switcher.swift').read_text()
with tempfile.TemporaryDirectory() as d:
    file=Path(d)/'periods.swift'
    file.write_text('import SwiftUI\n'+s[s.index('struct Budget:'):s.index('enum LoginBrowser:')]+s[s.index('private struct Periods'):s.index('private struct AccountMark')]+'''
let h=Budget(left:70,minutes:300,reset:3620)
let w=Budget(left:10,minutes:10080,reset:93600)
precondition(h.title=="5 ч" && w.title=="Неделя")
precondition(BudgetBar(item:h,now:20).countdown=="Через 1 ч 0 мин")
precondition(BudgetBar(item:h,now:3620).countdown=="Ожидается обновление")
precondition(BudgetBar(item:w,now:0).countdown=="Через 1 д 2 ч 0 мин")
private let shared = Periods([h,w])
precondition(shared.standard)
precondition(shared.cells([w])[0] == nil)
precondition(shared.cells([w])[1]?.left == 10)
precondition(shared.cells([w,h])[0]?.left == 70)
precondition(shared.cells([h])[1] == nil)
let other = Budget(left:35,minutes:120,reset:nil)
private let mixed = Periods([h,w,other])
precondition(!mixed.standard && mixed.cells([other,w])[0]?.title == "2 ч")
precondition(BudgetBar(item:other,now:0).countdown == "Дата неизвестна")
print("Period checks OK")
''')
    subprocess.run(['swift',str(file)],check=True)
