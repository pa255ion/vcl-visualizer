#!/usr/bin/env python3
"""VCL Desktop: one window for a live lesson.

Starts and stops `vcl serve` and the tutor (tools/tutor), with their options:
port, reach from the headset, a lesson library, Claude Code or the API, model,
effort, the folders the tutor may read, the course a session follows (a book or
syllabus), and which session (new, an earlier one, or a copy of a Claude Code
session). Shows the tutor's state live, the board and the Home page (sessions,
notes to revisit, the drawing library) in tabs, the lessons with a design
check, the headset (adb), and both programs' logs.

    tools/vcl-desktop            (runs it in the flake's `desktop` dev shell)

It talks to the tutor the way the web pages do: POST /tutor, {"op":"tutor"}
events on the server's WebSocket (docs/IR.md).
"""
from __future__ import annotations

import json
import os
import re
import shutil
import signal
import socket
import sys
import time
from pathlib import Path

from PySide6.QtCore import QProcess, QProcessEnvironment, QSettings, QSize, Qt, QTimer, QUrl
from PySide6.QtGui import QColor, QDesktopServices, QFont, QGuiApplication, QIcon, QPixmap, QTextCursor
from PySide6.QtNetwork import QNetworkAccessManager, QNetworkReply, QNetworkRequest

try:
    import segno  # QR codes for the phone
except ImportError:
    segno = None
from PySide6.QtWebSockets import QWebSocket
from PySide6.QtWidgets import (
    QApplication, QTabBar, QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFileDialog, QFormLayout, QFrame, QGroupBox, QHBoxLayout, QLabel,
    QLineEdit, QListWidget, QListWidgetItem, QMainWindow, QMessageBox, QPlainTextEdit, QPushButton, QRadioButton,
    QScrollArea, QSizePolicy, QSpinBox, QSplitter, QTabWidget, QTextBrowser, QVBoxLayout, QWidget,
)

try:
    from PySide6.QtWebEngineWidgets import QWebEngineView
except ImportError:  # the board then opens in a browser only
    QWebEngineView = None

ROOT = Path(__file__).resolve().parents[2]
VCL = ROOT / "zig-out" / "bin" / "vcl"
TUTOR = ROOT / "tools" / "tutor" / "tutor.mjs"
DATA = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local" / "share")) / "vcl" / "tutor"
APK = ROOT / "clients" / "unity" / "Builds" / "vcl-quest.apk"
MODELS = [("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"), ("claude-haiku-5-5", "Haiku 5.5")]
EFFORTS = ["low", "medium", "high", "xhigh", "max"]

COLORS = {"off": "#56637a", "starting": "#ffa726", "idle": "#ffa726", "live": "#66bb6a", "ready": "#66bb6a",
          "thinking": "#b58cff", "error": "#ef5350"}

STYLE = """
QWidget { font-size: 13px; }
QMainWindow, QWidget#side { background: #0e141d; }
QGroupBox { border: 1px solid #26324a; border-radius: 10px; margin-top: 14px; padding: 10px 8px 8px; color: #e8edf3; }
QGroupBox::title { subcontrol-origin: margin; left: 10px; padding: 0 4px; color: #8796ab; font-weight: 600; letter-spacing: 1px; }
QLabel { color: #e8edf3; }
QLabel[muted="true"] { color: #8796ab; }
QPushButton { background: #152030; color: #e8edf3; border: 1px solid #26324a; border-radius: 8px; padding: 5px 12px; }
QPushButton:hover { border-color: #7fe3ff; }
QPushButton:disabled { color: #56637a; }
QPushButton[primary="true"] { background: #1d5266; border-color: #2c7d96; }
QComboBox, QSpinBox, QLineEdit { background: #0b1018; color: #e8edf3; border: 1px solid #26324a; border-radius: 6px; padding: 3px 6px; }
QCheckBox, QRadioButton { color: #e8edf3; spacing: 7px; }
QRadioButton::indicator, QCheckBox::indicator { width: 13px; height: 13px; border: 1px solid #56637a; background: #0b1018; }
QRadioButton::indicator { border-radius: 7px; }
QCheckBox::indicator { border-radius: 3px; }
QRadioButton::indicator:checked, QCheckBox::indicator:checked { background: #7fe3ff; border-color: #7fe3ff; }
QScrollBar:vertical { background: #0e141d; width: 10px; margin: 0; }
QScrollBar::handle:vertical { background: #26324a; border-radius: 5px; min-height: 30px; }
QScrollBar::add-line, QScrollBar::sub-line { height: 0; }
QScrollBar:horizontal { background: #0e141d; height: 10px; }
QScrollBar::handle:horizontal { background: #26324a; border-radius: 5px; }
QSplitter::handle { background: #0e141d; }
QPlainTextEdit, QListWidget, QTextBrowser { background: #0b1018; color: #e8edf3; border: 1px solid #26324a; border-radius: 8px; }
QTabWidget::pane { border: 0; }
QTabBar::tab { background: #111823; color: #8796ab; padding: 7px 14px; border-top-left-radius: 8px; border-top-right-radius: 8px; }
QTabBar::tab:selected { background: #1b2636; color: #e8edf3; }
QStatusBar { color: #8796ab; }
"""


def lan_address() -> str:
    """This machine's address on the local network (for the headset)."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.0.2.1", 9))  # no packet is sent
        ip = s.getsockname()[0]
        s.close()
        return ip
    except OSError:
        return "127.0.0.1"


def tutor_sessions() -> list[dict]:
    """The tutor's saved sessions, newest first."""
    out = []
    root = DATA / "sessions"
    if not root.is_dir():
        return out
    for d in sorted(root.iterdir(), reverse=True):
        try:
            m = json.loads((d / "session.json").read_text())
        except (OSError, ValueError):
            continue
        m["dir"] = str(d)
        out.append(m)
    return out[:200]


def tutor_courses() -> list[dict]:
    """The tutor's courses (DATA/courses/NAME/course.json), by name."""
    out = []
    root = DATA / "courses"
    if not root.is_dir():
        return out
    for d in sorted(root.iterdir()):
        try:
            c = json.loads((d / "course.json").read_text())
        except (OSError, ValueError):
            continue
        c["name"] = d.name
        c["outline"] = (d / "outline.md").is_file()
        out.append(c)
    return out


def course_name(title: str) -> str:
    """A course's directory name from its title (as the tutor wants: a-z, 0-9, -)."""
    return re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:40] or "course"


def make_course(title: str, material: list[str]) -> str:
    """Make a course the way the tutor does (tools/tutor: createCourse); returns its name."""
    base = name = course_name(title)
    n = 2
    while (DATA / "courses" / name).exists():
        name, n = f"{base}-{n}", n + 1
    d = DATA / "courses" / name
    d.mkdir(parents=True)
    (d / "course.json").write_text(json.dumps({
        "title": title, "material": material,
        "created": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
    }, indent=2))
    return name


TAG = re.compile(r"<[^>]+>")


def claude_sessions(limit: int = 60) -> list[dict]:
    """Claude Code sessions on this machine (newest first): id, title, folder, when."""
    root = Path.home() / ".claude" / "projects"
    if not root.is_dir():
        return []
    files = []
    for proj in root.iterdir():
        if not proj.is_dir() or proj.name.endswith("-vcl-tutor-work") or "vcl-tutor" in proj.name:
            continue
        for f in proj.glob("*.jsonl"):
            try:
                files.append((f.stat().st_mtime, f))
            except OSError:
                pass
    files.sort(reverse=True)
    out = []
    for mtime, f in files[: limit * 2]:
        title, cwd = "", ""
        try:
            with f.open(errors="replace") as fh:
                for i, line in enumerate(fh):
                    if i > 400:
                        break
                    try:
                        d = json.loads(line)
                    except ValueError:
                        continue
                    if d.get("type") == "user" and not title:
                        cwd = d.get("cwd", cwd)
                        c = (d.get("message") or {}).get("content")
                        text = c if isinstance(c, str) else next((b.get("text", "") for b in (c or []) if isinstance(b, dict) and b.get("type") == "text"), "")
                        text = TAG.sub(" ", text).strip()
                        # Skip Claude Code's own notes (a resumed session's summary, caveats).
                        if text and not text.startswith(("Caveat:", "This session is being continued")):
                            title = " ".join(text.split())[:90]
                    if title:
                        break
        except OSError:
            continue
        if not title:
            continue
        out.append({"id": f.stem, "title": title, "cwd": cwd or f.parent.name, "mtime": mtime})
        if len(out) >= limit:
            break
    return out


class Proc:
    """A child program with its log, stopped with the app."""

    def __init__(self, name: str, log: QPlainTextEdit, on_state):
        self.name = name
        self.log = log
        self.on_state = on_state
        self.p = QProcess()
        self.p.setProcessChannelMode(QProcess.MergedChannels)
        self.p.setWorkingDirectory(str(ROOT))
        self.p.readyReadStandardOutput.connect(self._read)
        self.p.stateChanged.connect(lambda s: on_state())
        self.p.finished.connect(self._finished)

    def running(self) -> bool:
        return self.p.state() != QProcess.NotRunning

    def start(self, program: str, args: list[str]):
        self.append(f"$ {program} {' '.join(args)}\n", dim=True)
        self.p.start(program, args)

    def stop(self):
        if not self.running():
            return
        self.p.terminate()  # SIGTERM: the tutor stops its claude process and exits
        if not self.p.waitForFinished(4000):
            self.p.kill()
            self.p.waitForFinished(2000)

    def _read(self):
        text = bytes(self.p.readAllStandardOutput()).decode(errors="replace")
        text = "\n".join(l for l in text.split("\n") if "Git tree" not in l)
        self.append(text)

    def _finished(self, code, status):
        self.append(f"[{self.name} stopped: exit {code}]\n", dim=True)
        self.on_state()

    def append(self, text: str, dim: bool = False):
        cur = self.log.textCursor()
        cur.movePosition(QTextCursor.End)
        fmt = cur.charFormat()
        fmt.setForeground(QColor("#8796ab" if dim else "#e8edf3"))
        cur.setCharFormat(fmt)
        cur.insertText(text)
        self.log.setTextCursor(cur)
        self.log.ensureCursorVisible()
        if self.log.blockCount() > 4000:
            c = self.log.textCursor()
            c.movePosition(QTextCursor.Start)
            c.movePosition(QTextCursor.Down, QTextCursor.KeepAnchor, 1000)
            c.removeSelectedText()


class Main(QMainWindow):
    def __init__(self, opts: dict):
        super().__init__()
        self.opts = opts
        self.settings = QSettings("vcl", "desktop")
        self.setWindowTitle("VCL")
        self.resize(self.settings.value("size", QSize(1440, 900)))
        self.state = None  # the tutor's last state message
        self.fresh = False
        self.net = QNetworkAccessManager(self)
        self.ws = None

        self.server_log = QPlainTextEdit(readOnly=True)
        self.tutor_log = QPlainTextEdit(readOnly=True)
        for log in (self.server_log, self.tutor_log):
            log.setFont(QFont("monospace", 9))
            log.setMaximumBlockCount(5000)
        self.server = Proc("server", self.server_log, self.refresh)
        self.tutor = Proc("tutor", self.tutor_log, self.refresh)
        self.builder = Proc("build", self.server_log, self.refresh)

        side = QWidget(objectName="side")
        sv = QVBoxLayout(side)
        sv.addWidget(self.server_box())
        sv.addWidget(self.tutor_box())
        sv.addWidget(self.session_box())
        sv.addWidget(self.headset_box())
        sv.addStretch(1)
        scroll = QScrollArea(widgetResizable=True)
        scroll.setWidget(side)
        scroll.setMinimumWidth(380)
        scroll.setMaximumWidth(460)
        scroll.setFrameShape(QFrame.NoFrame)
        scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)  # its contents fit the width and wrap

        self.tabs = QTabWidget()
        self.board_view = self.web_tab("Board", "")
        self.home_view = self.web_tab("Home", "home.html")
        self.tabs.addTab(self.lessons_tab(), "Lessons")
        logs = QSplitter(Qt.Vertical)
        for title, w in (("Server", self.server_log), ("Tutor", self.tutor_log)):
            box = QGroupBox(title)
            QVBoxLayout(box).addWidget(w)
            logs.addWidget(box)
        self.logs_index = self.tabs.addTab(logs, "Logs")
        # Documents open in tabs of their own, which close; the first four stay.
        self.tabs.setTabsClosable(True)
        for i in range(self.tabs.count()):
            self.tabs.tabBar().setTabButton(i, QTabBar.RightSide, None)
        self.tabs.tabCloseRequested.connect(lambda i: i > self.logs_index and self.tabs.removeTab(i))

        split = QSplitter()
        split.addWidget(scroll)
        split.addWidget(self.tabs)
        split.setStretchFactor(1, 1)
        self.setCentralWidget(split)

        self.status_server = QLabel()
        self.status_tutor = QLabel()
        self.statusBar().addWidget(self.status_server)
        self.statusBar().addWidget(self.status_tutor)

        self.beat = QTimer(self, interval=10000, timeout=self.hello)
        self.beat.start()
        self.adb_timer = QTimer(self, interval=8000, timeout=self.check_adb)
        self.adb_timer.start()
        QTimer.singleShot(300, self.check_adb)
        self.refresh()
        if opts.get("autostart"):
            QTimer.singleShot(200, self.start_all)

    # ── side panels ──────────────────────────────────────────────────────

    def server_box(self) -> QGroupBox:
        box = QGroupBox("SERVER")
        f = QFormLayout(box)
        self.port = QSpinBox(minimum=1024, maximum=65535, value=int(self.settings.value("port", 8080)))
        self.lan = QCheckBox("Reachable from the headset and phone")
        self.lan.setChecked(self.settings.value("lan", "false") == "true")
        self.library = QLineEdit(self.settings.value("library", ""), placeholderText="lesson library folder (optional)")
        pick = QPushButton("…", maximumWidth=34, clicked=lambda: self.pick_dir(self.library))
        lib = QHBoxLayout()
        lib.addWidget(self.library)
        lib.addWidget(pick)
        self.server_state = QLabel()
        self.server_state.setWordWrap(True)
        self.server_btn = QPushButton(clicked=self.toggle_server)
        self.server_btn.setProperty("primary", True)
        self.browser_btn = QPushButton("Open in browser", clicked=lambda: QDesktopServices.openUrl(QUrl(self.base())))
        row = QHBoxLayout()
        row.addWidget(self.server_btn)
        row.addWidget(self.browser_btn)
        f.addRow("Port", self.port)
        f.addRow("", self.lan)
        f.addRow("Library", lib)
        f.addRow(self.server_state)
        f.addRow(row)
        # Opening it on a phone: filled from /info once the server is up and reachable.
        self.phone = QWidget()
        self.phone_layout = QVBoxLayout(self.phone)
        self.phone_layout.setContentsMargins(0, 6, 0, 0)
        self.phone.hide()
        f.addRow(self.phone)
        return box

    def load_phone(self):
        if not self.server.running():
            self.phone.hide()
            return
        reply = self.net.get(QNetworkRequest(QUrl(f"{self.base()}/info")))
        reply.finished.connect(lambda: self.show_phone(reply))

    def show_phone(self, reply):
        try:
            info = json.loads(bytes(reply.readAll()).decode()) if reply.error() == QNetworkReply.NoError else None
        except ValueError:
            info = None
        reply.deleteLater()
        while self.phone_layout.count():
            w = self.phone_layout.takeAt(0).widget()
            if w:
                w.deleteLater()
        if not info:
            self.phone.hide()
            return
        title = QLabel("<b>On your phone</b>")
        self.phone_layout.addWidget(title)
        if not info.get("reachable"):
            hint = QLabel("Only this computer can open the board. Tick “Reachable…” above (and restart the server) to open it on your phone.")
            hint.setWordWrap(True)
            hint.setProperty("muted", True)
            self.phone_layout.addWidget(hint)
            self.phone.show()
            return
        ways = []
        if info.get("tailscale"):
            ways.append(("Anywhere, with Tailscale", info["tailscale"], "The phone needs the Tailscale app on your tailnet."))
        if info.get("lan"):
            ways.append(("Same Wi-Fi", info["lan"], f"Your firewall must let devices in on port {info['port']}."))
        for name, ip, note in ways:
            url = f"http://{ip}:{info['port']}/home.html"
            row = QWidget()
            h = QHBoxLayout(row)
            h.setContentsMargins(0, 0, 0, 0)
            if segno:
                import io
                buf = io.BytesIO()
                segno.make(url, error="m").save(buf, kind="png", scale=3, border=2)
                pm = QPixmap()
                pm.loadFromData(buf.getvalue(), "PNG")
                qr = QLabel()
                qr.setPixmap(pm)
                qr.setToolTip(url)
                h.addWidget(qr)
            text = QLabel(f"<b>{name}</b><br><code>{ip}:{info['port']}</code><br><span style='color:#8796ab'>{note}</span>")
            text.setWordWrap(True)
            text.setTextInteractionFlags(Qt.TextSelectableByMouse)
            col = QVBoxLayout()
            col.addWidget(text)
            copy = QPushButton("Copy link", clicked=lambda _=False, u=url: QGuiApplication.clipboard().setText(u))
            col.addWidget(copy)
            h.addLayout(col, 1)
            self.phone_layout.addWidget(row)
        self.phone.show()

    def tutor_box(self) -> QGroupBox:
        box = QGroupBox("TUTOR")
        f = QFormLayout(box)
        self.via = QComboBox()
        self.via.addItem("Claude Code (your plan)", "claude")
        self.via.addItem("Claude API (API key)", "api")
        self.via.setCurrentIndex(max(0, self.via.findData(self.settings.value("via", "claude"))))
        self.model = QComboBox()
        for mid, name in MODELS:
            self.model.addItem(name, mid)
        self.model.setCurrentIndex(max(0, self.model.findData(self.settings.value("model", "claude-opus-5-5"))))
        self.effort = QComboBox()
        self.effort.addItems(EFFORTS)
        self.effort.setCurrentText(self.settings.value("effort", "low"))
        self.model.currentIndexChanged.connect(self.live_settings)
        self.effort.currentIndexChanged.connect(self.live_settings)
        self.tutor_state = QLabel()
        self.tutor_state.setWordWrap(True)
        self.tutor_btn = QPushButton(clicked=self.toggle_tutor)
        self.tutor_btn.setProperty("primary", True)
        self.all_btn = QPushButton("Start both", clicked=self.start_all)
        row = QHBoxLayout()
        row.addWidget(self.tutor_btn)
        row.addWidget(self.all_btn)
        f.addRow("Through", self.via)
        f.addRow("Model", self.model)
        f.addRow("Effort", self.effort)
        # Folders it may read (read-only; a course's material is added by itself).
        self.read_list = QListWidget()
        self.read_list.setMaximumHeight(72)
        self.read_list.setToolTip("The teacher can read and search these folders, nothing else, and can't change anything")
        try:
            dirs = json.loads(self.settings.value("read", "[]"))
        except ValueError:
            dirs = []
        for d in dirs:
            self.read_list.addItem(d)
        add = QPushButton("Add folder…", clicked=self.add_read)
        rm = QPushButton("Remove", clicked=self.remove_read)
        rrow = QHBoxLayout()
        rrow.addWidget(add)
        rrow.addWidget(rm)
        read_label = QLabel("Can read")
        read_label.setToolTip(self.read_list.toolTip())
        f.addRow(read_label, self.read_list)
        f.addRow("", rrow)
        f.addRow(self.tutor_state)
        f.addRow(row)
        return box

    def read_dirs(self) -> list[str]:
        return [self.read_list.item(i).text() for i in range(self.read_list.count())]

    def add_read(self):
        d = QFileDialog.getExistingDirectory(self, "A folder the tutor may read", str(Path.home()))
        if d and d not in self.read_dirs():
            self.read_list.addItem(d)
            self.read_changed()

    def remove_read(self):
        for it in self.read_list.selectedItems():
            self.read_list.takeItem(self.read_list.row(it))
        self.read_changed()

    def read_changed(self):
        self.save()
        if self.state:
            self.send({"cmd": "read", "dirs": self.read_dirs()})

    def session_box(self) -> QGroupBox:
        box = QGroupBox("SESSION")
        v = QVBoxLayout(box)
        crow = QHBoxLayout()
        crow.addWidget(QLabel("Course"))
        self.course_pick = QComboBox()
        self.course_pick.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
        self.course_pick.setMinimumContentsLength(14)
        self.course_pick.setToolTip("A new session follows this course: its outline, its material (which the teacher may read) and your progress")
        self.course_pick.activated.connect(lambda: (self.mode_new.setChecked(True), self.save()))
        crow.addWidget(self.course_pick, 1)
        crow.addWidget(QPushButton("New…", clicked=self.new_course))
        v.addLayout(crow)
        self.mode_new = QRadioButton("New session")
        self.mode_resume = QRadioButton("Resume")
        self.mode_from = QRadioButton("Start from a Claude Code session")
        self.mode_new.setChecked(True)
        self.resume_pick = QComboBox()
        self.from_pick = QComboBox()
        for c in (self.resume_pick, self.from_pick):
            c.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
            c.setMinimumContentsLength(20)
        self.resume_pick.activated.connect(lambda: self.mode_resume.setChecked(True))
        self.from_pick.activated.connect(lambda: self.mode_from.setChecked(True))
        self.session_hint = QLabel()
        self.session_hint.setProperty("muted", True)
        self.session_hint.setWordWrap(True)
        self.apply_session = QPushButton("Switch the running tutor to this", clicked=self.switch_session)
        refresh = QPushButton("Refresh lists", clicked=self.fill_sessions)
        v.addWidget(self.mode_new)
        v.addWidget(self.mode_resume)
        v.addWidget(self.resume_pick)
        v.addWidget(self.mode_from)
        v.addWidget(self.from_pick)
        v.addWidget(self.session_hint)
        row = QHBoxLayout()
        row.addWidget(self.apply_session)
        row.addWidget(refresh)
        v.addLayout(row)
        self.current = QLabel()
        self.current.setWordWrap(True)
        self.current.setTextInteractionFlags(Qt.TextSelectableByMouse)
        v.addWidget(self.current)
        docs = QHBoxLayout()
        for what, label in (("summary", "Study notes"), ("notes", "Notes"), ("transcript", "Transcript")):
            docs.addWidget(QPushButton(label, clicked=lambda _=False, w=what: self.send({"cmd": "get", "what": w})))
        v.addLayout(docs)
        self.write_notes = QPushButton("Write study notes", clicked=lambda: self.send({"cmd": "summary"}))
        v.addWidget(self.write_notes)
        cdocs = QHBoxLayout()
        self.outline_btn = QPushButton("Course outline", clicked=lambda: self.send({"cmd": "get", "what": "outline"}))
        self.progress_btn = QPushButton("Course progress", clicked=lambda: self.send({"cmd": "get", "what": "progress"}))
        cdocs.addWidget(self.outline_btn)
        cdocs.addWidget(self.progress_btn)
        v.addLayout(cdocs)
        self.fill_sessions()
        self.fill_courses()
        return box

    def fill_courses(self, select: str | None = None):
        cur = select or self.course_pick.currentData() or self.settings.value("course", "")
        self.course_pick.clear()
        self.course_pick.addItem("No course", "")
        for c in tutor_courses():
            self.course_pick.addItem(c.get("title") or c["name"], c["name"])
        self.course_pick.setCurrentIndex(max(0, self.course_pick.findData(cur)))

    def new_course(self):
        dlg = QDialog(self)
        dlg.setWindowTitle("New course")
        form = QFormLayout(dlg)
        title = QLineEdit(placeholderText="e.g. Mathematics for Machine Learning")
        material = QLineEdit(placeholderText="the book, notes or syllabus")
        pick_dir = QPushButton("Folder…", clicked=lambda: (d := QFileDialog.getExistingDirectory(dlg, "The course's material", str(Path.home()))) and material.setText(d))
        pick_file = QPushButton("File…", clicked=lambda: (f := QFileDialog.getOpenFileName(dlg, "The course's material", str(Path.home()), "Books and notes (*.pdf *.md *.txt *.tex *.html *.epub);;Any file (*)")[0]) and material.setText(f))
        mrow = QHBoxLayout()
        mrow.addWidget(material, 1)
        mrow.addWidget(pick_dir)
        mrow.addWidget(pick_file)
        hint = QLabel("The teacher reads the material (and only it, plus the folders under “Can read”), writes an outline from it in the first session, and keeps your progress between sessions.")
        hint.setWordWrap(True)
        hint.setProperty("muted", True)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(dlg.accept)
        buttons.rejected.connect(dlg.reject)
        form.addRow("Title", title)
        form.addRow("Material", mrow)
        form.addRow(hint)
        form.addRow(buttons)
        dlg.resize(560, dlg.sizeHint().height())
        if dlg.exec() != QDialog.Accepted:
            return
        t, m = title.text().strip(), material.text().strip()
        if not t or not m or not Path(m).expanduser().exists():
            QMessageBox.warning(self, "VCL", "A course needs a title and its material (a folder or file that exists).")
            return
        name = make_course(t, [str(Path(m).expanduser().resolve())])
        self.fill_courses(select=name)
        self.mode_new.setChecked(True)
        self.save()
        if self.tutor.running() and self.state and QMessageBox.question(
                self, "VCL", f"Start a session in “{t}” now?") == QMessageBox.Yes:
            self.send({"cmd": "new", "course": name})

    def headset_box(self) -> QGroupBox:
        box = QGroupBox("HEADSET")
        v = QVBoxLayout(box)
        self.adb_state = QLabel("checking…")
        self.adb_state.setWordWrap(True)
        v.addWidget(self.adb_state)
        row = QHBoxLayout()
        row.addWidget(QPushButton("Wi-Fi link", clicked=lambda: self.run_tool("quest-wifi", [str(ROOT / "tools" / "quest-wifi.sh")])))
        self.install_btn = QPushButton("Install app", clicked=self.install_apk)
        row.addWidget(self.install_btn)
        v.addLayout(row)
        self.apk_state = QLabel()
        self.apk_state.setProperty("muted", True)
        v.addWidget(self.apk_state)
        return box

    def web_tab(self, title: str, path: str):
        if QWebEngineView is None:
            lab = QLabel(f"Qt WebEngine isn't available here: use “Open in browser”.")
            self.tabs.addTab(lab, title)
            return None
        view = QWebEngineView()
        view.setProperty("vclPath", path)
        view.setHtml("<body style='background:#0b0f16;color:#8796ab;font:14px sans-serif;display:grid;place-items:center;height:90vh'>Start the server to see this.</body>")
        self.tabs.addTab(view, title)
        return view

    def lessons_tab(self) -> QWidget:
        w = QWidget()
        h = QHBoxLayout(w)
        left = QVBoxLayout()
        self.lesson_list = QListWidget()
        self.lesson_list.itemDoubleClicked.connect(self.play_lesson)
        left.addWidget(self.lesson_list)
        row = QHBoxLayout()
        row.addWidget(QPushButton("Play on the board", clicked=lambda: self.play_lesson(self.lesson_list.currentItem())))
        row.addWidget(QPushButton("Design check", clicked=self.check_lesson))
        row.addWidget(QPushButton("Check a file…", clicked=self.check_file))
        left.addLayout(row)
        h.addLayout(left, 1)
        self.check_out = QTextBrowser()
        self.check_out.setPlaceholderText("Pick a lesson and press Design check: the parser's warnings and the lesson-design advice (docs/LESSON-DESIGN.md).")
        h.addWidget(self.check_out, 1)
        self.fill_lessons()
        return w

    # ── processes ────────────────────────────────────────────────────────

    def base(self) -> str:
        return f"http://127.0.0.1:{self.port.value()}"

    def toggle_server(self):
        if self.server.running():
            if self.tutor.running():
                self.tutor.stop()
            self.server.stop()
        else:
            self.start_server()

    def start_server(self):
        if not VCL.exists():
            self.builder.start("zig", ["build"])
            self.builder.p.finished.connect(lambda *_: self.start_server() if VCL.exists() else None)
            return
        args = ["serve", "--port", str(self.port.value()), "--host", "0.0.0.0" if self.lan.isChecked() else "127.0.0.1"]
        if self.library.text().strip():
            args += ["--lessons", self.library.text().strip()]
        self.save()
        self.server.start(str(VCL), args)
        self.wait_for_server(40)

    def wait_for_server(self, tries: int):
        """Load the tabs once the server answers (not before: they would stay empty)."""
        if not self.server.running() or tries <= 0:
            return
        reply = self.net.get(QNetworkRequest(QUrl(f"{self.base()}/scene")))

        def done():
            ok = reply.error() == QNetworkReply.NoError
            reply.deleteLater()
            if ok:
                self.on_server_up()
            else:
                QTimer.singleShot(250, lambda: self.wait_for_server(tries - 1))

        reply.finished.connect(done)

    def on_server_up(self):
        if not self.server.running():
            return
        self.connect_ws()
        self.load_phone()
        for view in (self.board_view, self.home_view):
            if view is not None:
                view.setUrl(QUrl(f"{self.base()}/{view.property('vclPath')}"))
        self.fill_lessons()

    def toggle_tutor(self):
        if self.tutor.running():
            self.tutor.stop()
        else:
            self.start_tutor()

    def start_tutor(self):
        if not self.server.running():
            self.start_server()
            QTimer.singleShot(1500, self.start_tutor)
            return
        node = shutil.which("node")
        if not node:
            QMessageBox.warning(self, "VCL", "node isn't on the PATH: run the app with tools/vcl-desktop (the nix dev shell).")
            return
        if not (ROOT / "tools" / "tutor" / "node_modules").is_dir():
            self.tutor.start("npm", ["install", "--prefix", str(ROOT / "tools" / "tutor")])
            self.tutor.p.finished.connect(lambda *_: QTimer.singleShot(100, self.start_tutor))
            return
        args = [str(TUTOR), "--server", self.base(), "--no-repl", "--via", self.via.currentData(),
                "--model", self.model.currentData(), "--effort", self.effort.currentText()]
        if self.opts.get("data"):
            args += ["--data", self.opts["data"]]
        for d in self.read_dirs():
            args += ["--read", d]
        if self.course_pick.currentData() and not self.mode_resume.isChecked():  # a resumed session keeps its own course
            args += ["--course", self.course_pick.currentData()]
        if self.mode_resume.isChecked() and self.resume_pick.currentData():
            args += ["--resume", self.resume_pick.currentData()]
        elif self.mode_from.isChecked() and self.from_pick.currentData():
            if self.via.currentData() != "claude":
                QMessageBox.information(self, "VCL", "Starting from a Claude Code session needs “Claude Code” as the way through.")
                return
            args += ["--from-session", self.from_pick.currentData()]
        self.save()
        env = QProcessEnvironment.systemEnvironment()
        self.tutor.p.setProcessEnvironment(env)
        self.tutor.start(node, args)
        QTimer.singleShot(1500, self.hello)

    def start_all(self):
        if not self.server.running():
            self.start_server()
            QTimer.singleShot(1500, self.start_all)
            return
        if not self.tutor.running():
            self.start_tutor()

    def run_tool(self, name: str, cmd: list[str]):
        proc = Proc(name, self.server_log, self.refresh)
        proc.start(cmd[0], cmd[1:])
        proc.p.finished.connect(lambda *_: self.check_adb())
        self._keep = getattr(self, "_keep", []) + [proc]
        self.tabs.setCurrentIndex(self.logs_index)

    def install_apk(self):
        if not APK.exists():
            QMessageBox.information(self, "VCL", f"No app built yet ({APK}). Build it with:\nnix develop .#unity -c clients/unity/tools/build-quest.sh")
            return
        if QMessageBox.question(self, "VCL", f"Install the headset app built {time.strftime('%Y-%m-%d %H:%M', time.localtime(APK.stat().st_mtime))} on the connected headset?") != QMessageBox.Yes:
            return
        self.run_tool("install", [str(ROOT / "clients" / "unity" / "tools" / "install-quest.sh")])

    def check_adb(self):
        adb = shutil.which("adb")
        if APK.exists():
            self.apk_state.setText(f"App build: {time.strftime('%Y-%m-%d %H:%M', time.localtime(APK.stat().st_mtime))}")
        if not adb:
            self.adb_state.setText("adb isn't available (run in the nix dev shell).")
            return
        p = QProcess(self)
        p.finished.connect(lambda *_: self.show_adb(bytes(p.readAllStandardOutput()).decode(errors="replace")))
        p.start(adb, ["devices"])

    def show_adb(self, out: str):
        devs = [l.split("\t") for l in out.splitlines()[1:] if "\t" in l]
        ready = [d for d, s in devs if s == "device"]
        if ready:
            how = ", ".join(("Wi-Fi " if ":" in d else "USB ") + d for d in ready)
            port = self.port.value()
            hint = f"In the headset app, the server is ws://127.0.0.1:8093/ws over USB (adb reverse), or ws://{lan_address()}:{port}/ws on the LAN."
            self.adb_state.setText(f"● Connected: {how}\n{hint}")
            self.adb_state.setStyleSheet("color: #66bb6a")
        else:
            self.adb_state.setText("No headset connected (USB with developer mode, or the Wi-Fi link).")
            self.adb_state.setStyleSheet("color: #8796ab")
        self.install_btn.setEnabled(bool(ready))

    # ── the tutor's state (WebSocket) ────────────────────────────────────

    def connect_ws(self):
        if self.ws:
            self.ws.abort()
        self.ws = QWebSocket()
        self.ws.textMessageReceived.connect(self.on_ws)
        self.ws.connected.connect(self.hello)
        self.ws.disconnected.connect(lambda: QTimer.singleShot(2000, lambda: self.server.running() and self.connect_ws()))
        self.ws.open(QUrl(f"ws://127.0.0.1:{self.port.value()}/ws"))

    def send(self, msg: dict):
        if not self.server.running():
            return
        req = QNetworkRequest(QUrl(f"{self.base()}/tutor"))
        req.setHeader(QNetworkRequest.ContentTypeHeader, "application/json")
        self.net.post(req, json.dumps({"from": "viewer", **msg}).encode())

    def hello(self):
        if not self.server.running():
            return
        self.fresh = False
        self.send({"cmd": "hello"})
        QTimer.singleShot(1500, lambda: (not self.fresh) and self.set_state(None))

    def on_ws(self, text: str):
        for line in text.split("\n"):
            if not line.startswith('{"op":"tutor"'):
                continue
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if m.get("from") != "tutor":
                continue
            k = m.get("kind")
            if k == "state":
                self.fresh = True
                self.set_state(m)
            elif k == "doc":
                self.show_doc(m)
            elif k == "error":
                self.statusBar().showMessage(f"Tutor: {m.get('text')}", 8000)
            elif k == "reading":
                self.statusBar().showMessage(f"Tutor {m.get('text')}", 6000)
            elif k == "course":
                self.statusBar().showMessage(f"Course {m.get('what')} updated", 6000)
                self.fill_courses()
            elif k == "note":
                n = m.get("note", {})
                self.statusBar().showMessage(f"Note ({n.get('tag')}): {n.get('text')}", 8000)

    def set_state(self, m):
        was = (self.state or {}).get("session", {}).get("id")
        self.state = m
        if m and m.get("session", {}).get("id") != was:
            self.fill_sessions()
        self.refresh()

    def live_settings(self):
        self.save()
        if self.state:
            self.send({"cmd": "set", "model": self.model.currentData(), "effort": self.effort.currentText()})

    def switch_session(self):
        if not self.tutor.running() or not self.state:
            self.start_tutor()
            return
        if self.mode_new.isChecked():
            self.send({"cmd": "new", "course": self.course_pick.currentData() or None})
        elif self.mode_resume.isChecked() and self.resume_pick.currentData():
            self.send({"cmd": "resume", "id": self.resume_pick.currentData()})
        elif self.mode_from.isChecked() and self.from_pick.currentData():
            self.send({"cmd": "fork", "from": self.from_pick.currentData()})

    def show_doc(self, m: dict):
        names = {"summary": "Study notes", "notes": "Notes", "transcript": "Transcript", "outline": "Outline", "progress": "Progress"}
        view = QTextBrowser()
        view.setOpenExternalLinks(True)
        view.setMarkdown(m.get("text") or f"*No {names.get(m.get('what'), 'document').lower()} yet.*")
        idx = self.tabs.addTab(view, f"{names.get(m.get('what'), 'Doc')}: {(m.get('title') or 'session')[:24]}")
        self.tabs.setCurrentIndex(idx)

    # ── lists ────────────────────────────────────────────────────────────

    def fill_sessions(self):
        cur_r, cur_f = self.resume_pick.currentData(), self.from_pick.currentData()
        self.resume_pick.clear()
        for s in tutor_sessions():
            when = (s.get("updated") or s.get("started") or "")[:16].replace("T", " ")
            self.resume_pick.addItem(f"{s.get('title') or 'Untitled'}  ·  {when}  ·  {s.get('turns', 0)} turns", s.get("id"))
        if self.resume_pick.count() == 0:
            self.resume_pick.addItem("(no saved sessions yet)", None)
        self.from_pick.clear()
        for c in claude_sessions():
            proj = Path(c["cwd"]).name if c["cwd"].startswith("/") else c["cwd"]
            self.from_pick.addItem(f"{c['title']}  ·  {proj}  ·  {time.strftime('%m-%d %H:%M', time.localtime(c['mtime']))}", c["id"])
        if self.from_pick.count() == 0:
            self.from_pick.addItem("(no Claude Code sessions found)", None)
        for combo, val in ((self.resume_pick, cur_r), (self.from_pick, cur_f)):
            i = combo.findData(val)
            if i >= 0:
                combo.setCurrentIndex(i)

    def fill_lessons(self):
        self.lesson_list.clear()
        try:
            for l in json.loads((ROOT / "viewer" / "lessons" / "index.json").read_text()):
                it = QListWidgetItem(l["title"])
                it.setData(Qt.UserRole, (l["file"], ROOT / "viewer" / "lessons" / l["file"]))
                self.lesson_list.addItem(it)
        except (OSError, ValueError):
            pass
        lib = self.library.text().strip()
        if lib and Path(lib).is_dir():
            for f in sorted(Path(lib).rglob("*")):
                if f.suffix in (".vcl", ".md") and not any(p.startswith(".") for p in f.relative_to(lib).parts):
                    if f.suffix == ".md" and "```vcl" not in f.read_text(errors="replace"):
                        continue
                    rel = f.relative_to(lib).as_posix()
                    it = QListWidgetItem(f"📚 {rel}")
                    it.setData(Qt.UserRole, (f"library/{rel}", f))
                    self.lesson_list.addItem(it)

    def play_lesson(self, item):
        if not item:
            return
        name, _ = item.data(Qt.UserRole)
        if not self.server.running():
            self.start_server()
            QTimer.singleShot(1500, lambda: self.play_lesson(item))
            return
        if name.startswith("library/") and not self.library.text().strip():
            return
        lesson = name if name.startswith("library/") else name.removesuffix(".vcl")
        url = QUrl(f"{self.base()}/?lesson={lesson}")
        if self.board_view is not None:
            self.board_view.setUrl(url)
            self.tabs.setCurrentIndex(0)
        else:
            QDesktopServices.openUrl(url)

    def check_lesson(self):
        item = self.lesson_list.currentItem()
        if item:
            self.run_check(item.data(Qt.UserRole)[1])

    def check_file(self):
        f, _ = QFileDialog.getOpenFileName(self, "Check a lesson", str(Path.home()), "Lessons (*.vcl *.md)")
        if f:
            self.run_check(Path(f))

    def run_check(self, path: Path):
        if not VCL.exists():
            self.check_out.setPlainText("Build the parser first (zig build), or start the server once.")
            return
        p = QProcess(self)
        p.setProcessChannelMode(QProcess.MergedChannels)
        p.setWorkingDirectory(str(ROOT))
        self.check_out.setPlainText(f"Checking {path.name}…")

        def done(*_):
            out = "\n".join(l for l in bytes(p.readAllStandardOutput()).decode(errors="replace").splitlines() if "Git tree" not in l)
            rows = []
            for l in out.splitlines():
                m = re.match(r"^(.*?):(\d+): (error|warning|design): (.*)$", l)
                if m:
                    color = {"error": "#ef5350", "warning": "#ffa726", "design": "#b58cff"}[m.group(3)]
                    rows.append(f"<p><b style='color:{color}'>line {m.group(2)} · {m.group(3)}</b><br>{m.group(4)}</p>")
                else:
                    rows.append(f"<p style='color:#8796ab'>{l}</p>")
            ok = not any("error" in r for r in rows)
            head = f"<h3>{path.name}</h3><p style='color:{'#66bb6a' if ok else '#ef5350'}'>{'No errors.' if ok else 'Errors to fix.'}</p>"
            self.check_out.setHtml(head + "".join(rows))

        p.finished.connect(done)
        p.start(str(VCL), ["check", "--design", str(path)])

    # ── misc ─────────────────────────────────────────────────────────────

    def pick_dir(self, edit: QLineEdit):
        d = QFileDialog.getExistingDirectory(self, "Choose a folder", edit.text() or str(Path.home()))
        if d:
            edit.setText(d)
            self.save()
            self.fill_lessons()

    def refresh(self):
        srv = self.server.running()
        self.server_btn.setText("Stop server" if srv else "Start server")
        self.browser_btn.setEnabled(srv)
        lan = f" · on the network: {lan_address()}:{self.port.value()}" if srv and self.lan.isChecked() else ""
        self.server_state.setText(f"● {'Live at ' + self.base() + lan if srv else 'Stopped'}")
        self.server_state.setStyleSheet(f"color: {COLORS['live' if srv else 'off']}")
        for w in (self.port, self.lan, self.library):
            w.setEnabled(not srv)
        if not srv:
            self.phone.hide()

        tut = self.tutor.running()
        s = self.state
        if not tut:
            ls, text = "off", "Not running"
        elif not s:
            ls, text = "starting", "Starting…"
        elif s.get("busy"):
            ls, text = "thinking", "Thinking…"
        elif s.get("via") == "claude" and not (s.get("claude") or {}).get("running"):
            ls, text = "idle", "Connected · Claude starts on the first question"
        else:
            pid = (s.get("claude") or {}).get("pid")
            ls, text = "ready", f"Active{f' · claude pid {pid}' if pid else ''}"
        self.tutor_state.setText(f"● {text}")
        self.tutor_state.setStyleSheet(f"color: {COLORS[ls]}")
        self.tutor_btn.setText("Stop tutor" if tut else "Start tutor")
        self.all_btn.setEnabled(not (srv and tut))
        self.via.setEnabled(not tut)
        self.apply_session.setText("Switch the running tutor to this" if tut else "Start the tutor with this")
        self.write_notes.setEnabled(bool(s and s.get("session", {}).get("title")))
        for b in (self.outline_btn, self.progress_btn):
            b.setEnabled(bool(s and s.get("course")))
        if s:
            ss = s["session"]
            frm = f"<br>copied from Claude Code session <code>{ss['from'][:8]}</code>" if ss.get("from") else ""
            course = s.get("course")
            if course:
                frm += f"<br>course: <b>{course['title']}</b>{'' if course.get('outline') else ' (outline on the first question)'}"
            resume = (s.get("claude") or {}).get("resume")
            self.current.setText(
                f"<b>{ss.get('title') or 'New session'}</b> · {ss.get('turns', 0)} turns · {len(s.get('notes', []))} notes{frm}"
                f"<br><span style='color:#8796ab'>id <code>{ss['id']}</code>"
                + (f"<br>{ss['dir']}" if ss.get("dir") else "")
                + (f"<br><code>{resume}</code>" if resume else "") + "</span>")
            self.current.setTextFormat(Qt.RichText)
            for combo, val in ((self.model, s.get("model")), (self.effort, s.get("effort"))):
                i = combo.findData(val) if combo is self.model else combo.findText(val or "")
                if i >= 0 and i != combo.currentIndex():
                    combo.blockSignals(True)
                    combo.setCurrentIndex(i)
                    combo.blockSignals(False)
        else:
            self.current.setText("")
        self.session_hint.setText({
            True: "The tutor is running: switching keeps it running and changes its conversation (the board follows).",
            False: "Chosen when the tutor starts. A copy of a Claude Code session keeps what it knew; the original is untouched.",
        }[tut])
        self.status_server.setText(f"  server: {'live' if srv else 'stopped'}  ")
        self.status_tutor.setText(f"  tutor: {text.lower()}  ")

    def save(self):
        st = self.settings
        st.setValue("port", self.port.value())
        st.setValue("lan", "true" if self.lan.isChecked() else "false")
        st.setValue("library", self.library.text().strip())
        st.setValue("via", self.via.currentData())
        st.setValue("model", self.model.currentData())
        st.setValue("effort", self.effort.currentText())
        st.setValue("read", json.dumps(self.read_dirs()))
        st.setValue("course", self.course_pick.currentData() or "")

    def closeEvent(self, ev):
        running = [p.name for p in (self.server, self.tutor) if p.running()]
        if running and not self.opts.get("autostart") and QMessageBox.question(
                self, "VCL", f"Stop the {' and '.join(running)} and quit?") != QMessageBox.Yes:
            ev.ignore()
            return
        self.settings.setValue("size", self.size())
        self.save()
        self.tutor.stop()
        self.server.stop()
        ev.accept()


def main():
    args = sys.argv[1:]
    opts = {"autostart": "--autostart" in args}
    if "--data" in args:
        global DATA
        opts["data"] = args[args.index("--data") + 1]
        DATA = Path(opts["data"])
    shot = args[args.index("--screenshot") + 1] if "--screenshot" in args else None
    # (Not --ignore-gpu-blocklist: where the GPU path fails, it leaves every tab blank.)
    os.environ.setdefault("QTWEBENGINE_CHROMIUM_FLAGS", "--autoplay-policy=no-user-gesture-required")
    app = QApplication([sys.argv[0]])
    app.setApplicationName("VCL")
    app.setDesktopFileName("vcl-desktop")  # the launcher (tools/desktop/install-launcher.sh): its icon in the taskbar
    app.setWindowIcon(QIcon(str(Path(__file__).with_name("vcl.png"))))  # (Qt here has no SVG image plugin)
    app.setStyleSheet(STYLE)
    win = Main(opts)
    win.show()
    signal.signal(signal.SIGINT, lambda *_: win.close())
    if shot:  # for tests: a picture of the window after a while, then quit
        tab = int(args[args.index("--tab") + 1]) if "--tab" in args else 0
        after = float(args[args.index("--after") + 1]) * 1000 if "--after" in args else 6000

        def snap():
            win.tabs.setCurrentIndex(tab)
            QTimer.singleShot(1500, lambda: (win.grab().save(shot), win.close()))

        QTimer.singleShot(int(after), snap)
    tick = QTimer(interval=300, timeout=lambda: None)  # lets Python see Ctrl-C
    tick.start()
    sys.exit(app.exec())


if __name__ == "__main__":
    main()
