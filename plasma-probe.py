"""Private session only: verify alpha composition with a known source."""
import os
import subprocess
from pathlib import Path
from PySide6.QtCore import Qt, QTimer, QRect
from PySide6.QtGui import QPainter, QColor
from PySide6.QtWidgets import QApplication, QWidget

runtime=Path(os.environ["XDG_RUNTIME_DIR"])

class Sample(QWidget):
    def keyPressEvent(self,event):
        if event.key()==Qt.Key.Key_W:
            (runtime/"key").touch()
        if event.key()==Qt.Key.Key_V and event.modifiers() & Qt.KeyboardModifier.ControlModifier:
            if app.clipboard().text()=="relay ✓\nsecond line":
                (runtime/"paste").touch()
    def mousePressEvent(self,event):
        (runtime/"click").touch()
    def paintEvent(self,event):
        p=QPainter(self)
        p.fillRect(self.rect(),QColor(24,112,180))
        if self.active:
            p.fillRect(patch,QColor(220,60,60,128))
        p.end()

app=QApplication([])
sample=Sample()
sample.active=False
sample.setWindowTitle("DankRelay composition check")
patch=QRect(1500,620,160,160)
def toggle():
    sample.active=not sample.active
    sample.update(patch)
QTimer.singleShot(2800,sample.showFullScreen)
QTimer.singleShot(3300,sample.activateWindow)
QTimer.singleShot(3700,toggle)
QTimer.singleShot(4550,toggle)
def vulkan():
    subprocess.run(["vkcube","--wsi","xcb","--c","90"],check=True,timeout=10)
    (runtime/"cube").touch()
    app.quit()
QTimer.singleShot(5300,vulkan)
app.exec()
