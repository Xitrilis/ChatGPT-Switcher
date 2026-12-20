from pathlib import Path
import tempfile,subprocess
s=(Path(__file__).resolve().parents[1]/"src/Switcher.swift").read_text()
with tempfile.TemporaryDirectory() as d:
 p=Path(d)/"verify.swift"
 p.write_text("import Foundation\n"+s[s.index("private func validSeed"):s.index("// A child process")]+s[s.index("import CryptoKit"):s.index("private class BrowserAX")]+"""
let seed="GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
precondition(tokenForSafari(seed,now:31)=="287082")
precondition(tokenForSafari(seed,now:59)==nil)
precondition(tokenForSafari(seed,now:1111111111)=="050471")
precondition(tokenForSafari("",now:31)==nil)
precondition(mfaStatus("Неверный код. Попробуйте еще раз.",sent:true)?.contains("отклонил")==true)
precondition(mfaStatus("Incorrect code",sent:true)?.contains("отклонил")==true)
precondition(mfaStatus("Введите код",sent:false)==nil)
precondition(mfaStatus("Введите код",sent:true)?.contains("отправлен")==true)
precondition(mfaStatus("Выберите способ подтверждения своей личности",sent:true)?.contains("Выберите")==true)
print("Safari OTP checks OK")
""")
 subprocess.run(["swift",str(p)],check=True)
