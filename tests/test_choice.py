import pathlib, sys, unittest
sys.path.insert(0,str(pathlib.Path(__file__).resolve().parents[1]/"src"))
from browser import decide

class Choice(unittest.TestCase):
    target="four@example.org"
    labels=["Да, это мой аккаунт", "Продолжить с другим аккаунтом"]
    def test_exact(self):
        self.assertEqual(decide("С возвращением FOUR@example.org",self.labels,self.target),("match",0))
    def test_another(self):
        self.assertEqual(decide("notfour@example.org",self.labels,self.target),("other",1))
    def test_en(self):
        self.assertEqual(decide("one@example.org",["Yes, that's me","Use another account"],self.target),("other",1))
    def test_ambiguous(self):
        for body in ("f***@example.org".replace("@",""),"four@example.org one@example.org",""):
            self.assertIsNone(decide(body,self.labels,self.target))
    def test_picker(self):
        self.assertEqual(decide("one@example.org four@example.org",["one@example.org",self.target,"Use another account"],self.target),("match",1))
    def test_consent(self):
        self.assertIsNone(decide(self.target,["Continue"],self.target,True))
        self.assertEqual(decide("Codex "+self.target,["Continue"],self.target,True),("match",0))
        self.assertIsNone(decide("Codex one@example.org",["Continue"],self.target,True))
