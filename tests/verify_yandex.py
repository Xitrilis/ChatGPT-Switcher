from pathlib import Path
import subprocess,tempfile
s=(Path(__file__).resolve().parents[1]/"src/Switcher.swift").read_text()
with tempfile.TemporaryDirectory() as d:
    p=Path(d)/"panel.swift"
    panel=s[s.index("private func mfaStatus"):s.index("private final class SafariEntry")]+s[s.index("private func yandexOTPPage"):]
    panel=panel.replace("if validSeed(seed) && !AXIsProcessTrusted()", "if false").replace("app.isActive","active").replace("Int(Date().timeIntervalSince1970)","clockValue")
    p.write_text("import AppKit\n"+s[s.index("private func validSeed"):s.index("// A child process")]+s[s.index("import CryptoKit"):s.index("private func mfaStatus")]+panel+"""
var active=true
var clockValue=31
let application=NSApplication.shared
extension YandexHelper {
    func check() {
        panel.contentView!.layoutSubtreeIfNeeded()
        precondition(panel.isVisible && code.frame.width>100 && code.frame.height>10)
        precondition(code.title=="Показать код")
        code.performClick(nil)
        precondition(code.title=="287082")
        clockValue=46
        update()
        precondition(code.title=="Показать код")
        clockValue=59
        reveal()
        precondition(waiting && code.title=="Показать код")
        clockValue=61
        reveal()
        precondition(code.title.count==6)
        active=false
        update()
        precondition(!panel.isVisible && code.title=="Показать код")
        close()
        precondition(timer?.isValid==false)
    }
}
YandexHelper(id:2,email:"",seed:"GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",app:.current).check()
let otp=URL(string:"https://auth.openai.com/mfa/challenge")!
precondition(yandexOTPPage(otp,text:"код из приложения-аутентификатора",label:"код"))
precondition(yandexOTPPage(otp,text:"authenticator app",label:"code"))
let challenge=URL(string:"https://auth.openai.com/mfa-challenge/example")!
precondition(yandexOTPPage(challenge,text:"проверьте приложение для аутентификации",label:"код"))
precondition(!yandexOTPPage(challenge,text:"код из письма",label:"код"))
for url in ["https://auth.openai.com/mfa-challenge-fake/x","https://auth.openai.com.example.org/mfa","https://auth.openai.com/mfa2","http://auth.openai.com/mfa","https://auth.openai.com/log-in","https://x@auth.openai.com/mfa"] {
    precondition(!yandexOTPPage(URL(string:url)!,text:"authenticator app",label:"code"))
}
for text in ["sms","email code","invalid code","recovery code"] {
    precondition(!yandexOTPPage(otp,text:text+" authenticator app",label:"code"))
}
print("Yandex panel and OTP checks OK")
""")
    subprocess.run(["swift",str(p)],check=True)
