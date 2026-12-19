//! Python bindings for `opendive-core`, built by maturin as `opendive._core`.

#[pyo3::pymodule]
mod _core {
    use opendive_core::commands::{
        self, Command, DrawOptions, Frame, LineParser, MAX_LABEL_CHARS, MAX_OPEN_CHARS,
        MAX_POINT_CHARS, MAX_SAY_CHARS, MAX_TASK_CHARS, MAX_TYPE_CHARS, MAX_WAIT_MS, MIN_COPY_PX,
        Options, Outcome, Rejected, Space, Target, TaskOp,
    };
    use opendive_core::events::{Event, event_plan};
    use opendive_core::gate;
    use pyo3::exceptions::PyValueError;
    use pyo3::prelude::*;
    use pyo3::types::PyDict;

    /// Version of the `opendive-core` crate (`Cargo.toml` is the single source).
    #[pyfunction]
    pub fn core_version() -> &'static str {
        opendive_core::VERSION
    }

    fn space_from_str(space: &str) -> PyResult<Space> {
        match space {
            "pixels" => Ok(Space::Pixels),
            "norm1000" => Ok(Space::Norm1000),
            other => Err(PyValueError::new_err(format!(
                "unknown coordinate space {other:?}; use \"pixels\" or \"norm1000\""
            ))),
        }
    }

    fn frame_from(width: Option<u32>, height: Option<u32>) -> PyResult<Option<Frame>> {
        match (width, height) {
            (None, None) => Ok(None),
            (Some(w), Some(h)) if w > 0 && h > 0 => Ok(Some(Frame {
                width: w,
                height: h,
            })),
            (Some(_), Some(_)) => Err(PyValueError::new_err("width and height must be > 0")),
            _ => Err(PyValueError::new_err(
                "pass both width and height, or neither",
            )),
        }
    }

    fn options_from(width: Option<u32>, height: Option<u32>, space: &str) -> PyResult<Options> {
        Ok(Options {
            frame: frame_from(width, height)?,
            space: space_from_str(space)?,
        })
    }

    /// One parsed command.
    #[pyclass(name = "Command")]
    #[derive(Clone)]
    pub struct PyCommand {
        inner: Command,
    }

    #[pymethods]
    impl PyCommand {
        /// The verb, as the grammar spells it (`click`, `type`, ...).
        #[getter]
        fn verb(&self) -> &'static str {
            self.inner.verb()
        }

        /// The canonical line; parsing it again gives the same command.
        #[getter]
        fn line(&self) -> String {
            self.inner.line()
        }

        /// The arguments, as a dict.
        #[getter]
        fn args<'py>(&self, py: Python<'py>) -> PyResult<Bound<'py, PyDict>> {
            let d = PyDict::new(py);
            match &self.inner {
                Command::Move { x, y } | Command::Double { x, y } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                }
                Command::Click {
                    x,
                    y,
                    button,
                    count,
                    element,
                } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                    d.set_item("button", button.as_str())?;
                    d.set_item("count", *count)?;
                    if let Some(index) = element {
                        d.set_item("element", *index)?;
                    }
                }
                Command::Drag { x1, y1, x2, y2 } => {
                    d.set_item("x1", *x1)?;
                    d.set_item("y1", *y1)?;
                    d.set_item("x2", *x2)?;
                    d.set_item("y2", *y2)?;
                }
                Command::Scroll { x, y, dx, dy } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                    d.set_item("dx", *dx)?;
                    d.set_item("dy", *dy)?;
                }
                Command::Type { text }
                | Command::Open { text }
                | Command::Say { text }
                | Command::Point { text }
                | Command::Done { text } => {
                    d.set_item("text", text)?;
                }
                Command::TypeElement { element, text } => {
                    d.set_item("element", *element)?;
                    d.set_item("text", text)?;
                }
                Command::Press { keys } => {
                    d.set_item("keys", keys.clone())?;
                }
                Command::Hold { target } | Command::Release { target } => match target {
                    Target::Key(key) => d.set_item("key", key)?,
                    Target::Mouse(button) => {
                        d.set_item("key", "mouse")?;
                        d.set_item("button", button.as_str())?;
                    }
                    Target::All => d.set_item("key", "all")?,
                },
                Command::Wait { ms } => {
                    d.set_item("ms", *ms)?;
                }
                Command::Inspect { x, y, w, h } | Command::Copy { x, y, w, h } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                    d.set_item("w", *w)?;
                    d.set_item("h", *h)?;
                }
                Command::Task { op } => match op {
                    TaskOp::Add(text) => {
                        d.set_item("op", "add")?;
                        d.set_item("text", text)?;
                    }
                    TaskOp::Activate(id) => {
                        d.set_item("op", "activate")?;
                        d.set_item("id", *id)?;
                    }
                    TaskOp::Done(id) => {
                        d.set_item("op", "done")?;
                        d.set_item("id", *id)?;
                    }
                },
                Command::ElementPoint { element, label } => {
                    d.set_item("element", *element)?;
                    d.set_item("label", label)?;
                }
                Command::Circle {
                    x,
                    y,
                    r,
                    label,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                        d.set_item("r", *r)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Arrow {
                    x1,
                    y1,
                    x2,
                    y2,
                    label,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x1", *x1)?;
                        d.set_item("y1", *y1)?;
                        d.set_item("x2", *x2)?;
                        d.set_item("y2", *y2)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Box {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                        d.set_item("w", *w)?;
                        d.set_item("h", *h)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Highlight {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                        d.set_item("w", *w)?;
                        d.set_item("h", *h)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Ellipse {
                    x,
                    y,
                    w,
                    h,
                    label,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                        d.set_item("w", *w)?;
                        d.set_item("h", *h)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Line {
                    x1,
                    y1,
                    x2,
                    y2,
                    opts,
                } => {
                    d.set_item("x1", *x1)?;
                    d.set_item("y1", *y1)?;
                    d.set_item("x2", *x2)?;
                    d.set_item("y2", *y2)?;
                    put_draw_options(&d, opts)?;
                }
                Command::Stroke { pts, opts } => {
                    let rows: Vec<Vec<u32>> = pts.iter().map(|&(x, y)| vec![x, y]).collect();
                    d.set_item("pts", rows)?;
                    put_draw_options(&d, opts)?;
                }
                Command::Step {
                    n,
                    x,
                    y,
                    label,
                    element,
                    opts,
                } => {
                    d.set_item("n", *n)?;
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                    }
                    d.set_item("label", label.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Label {
                    x,
                    y,
                    text,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                    }
                    d.set_item("text", text.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Card {
                    x,
                    y,
                    text,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)? {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                    }
                    d.set_item("text", text.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Text { x, y, text, opts } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                    d.set_item("text", text.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Pen { x, y, moves, opts } | Command::Marker { x, y, moves, opts } => {
                    let rows: Vec<Vec<i32>> = moves.iter().map(|&(dx, dy)| vec![dx, dy]).collect();
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                    d.set_item("moves", rows)?;
                    put_draw_options(&d, opts)?;
                }
                Command::Erase { id, rect } => {
                    if let Some(id) = id {
                        d.set_item("id", id)?;
                    } else if let Some((x, y, w, h)) = rect {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                        d.set_item("w", *w)?;
                        d.set_item("h", *h)?;
                    }
                }
                Command::Answer {
                    at,
                    text,
                    element,
                    opts,
                } => {
                    if !put_element(&d, *element)?
                        && let Some((x, y)) = at
                    {
                        d.set_item("x", *x)?;
                        d.set_item("y", *y)?;
                    }
                    d.set_item("text", text.clone())?;
                    put_draw_options(&d, opts)?;
                }
                Command::Clear => {}
            }
            Ok(d)
        }

        /// The OS-level events this command expands to (what dry-run prints).
        #[getter]
        fn events(&self) -> Vec<String> {
            event_plan(&self.inner).iter().map(Event::line).collect()
        }

        /// The structured event plan (what live execution posts).
        #[getter]
        fn plan(&self) -> Vec<PyEvent> {
            event_plan(&self.inner)
                .into_iter()
                .map(|inner| PyEvent { inner })
                .collect()
        }

        fn __repr__(&self) -> String {
            format!("Command({:?})", self.inner.line())
        }
    }

    /// One OS-level event of a command's plan.
    #[pyclass(name = "Event")]
    #[derive(Clone)]
    pub struct PyEvent {
        inner: Event,
    }

    #[pymethods]
    impl PyEvent {
        /// `mouse_move`, `mouse_down`, `mouse_up`, `scroll`, `key_down`, `key_up`,
        /// `type_text`, `wait`, `open`, `say`, `done`, `release_all`.
        #[getter]
        fn kind(&self) -> &'static str {
            match &self.inner {
                Event::MouseMove { .. } => "mouse_move",
                Event::MouseDown { .. } => "mouse_down",
                Event::MouseUp { .. } => "mouse_up",
                Event::Scroll { .. } => "scroll",
                Event::KeyDown { .. } => "key_down",
                Event::KeyUp { .. } => "key_up",
                Event::TypeText { .. } => "type_text",
                Event::Wait { .. } => "wait",
                Event::Open { .. } => "open",
                Event::Say { .. } => "say",
                Event::Done { .. } => "done",
                Event::ReleaseAll => "release_all",
            }
        }

        #[getter]
        fn args<'py>(&self, py: Python<'py>) -> PyResult<Bound<'py, PyDict>> {
            let d = PyDict::new(py);
            match &self.inner {
                Event::MouseMove { x, y } => {
                    d.set_item("x", *x)?;
                    d.set_item("y", *y)?;
                }
                Event::MouseDown { button } | Event::MouseUp { button } => {
                    d.set_item("button", button.as_str())?;
                }
                Event::Scroll { dx, dy } => {
                    d.set_item("dx", *dx)?;
                    d.set_item("dy", *dy)?;
                }
                Event::KeyDown { key } | Event::KeyUp { key } => {
                    d.set_item("key", key)?;
                }
                Event::TypeText { text }
                | Event::Open { text }
                | Event::Say { text }
                | Event::Done { text } => {
                    d.set_item("text", text)?;
                }
                Event::Wait { ms } => {
                    d.set_item("ms", *ms)?;
                }
                Event::ReleaseAll => {}
            }
            Ok(d)
        }

        fn __repr__(&self) -> String {
            format!("Event({:?})", self.inner.line())
        }
    }

    /// The safety gate's verdict for a command: `allow`, `confirm` or `deny`.
    #[pyclass(name = "Verdict")]
    #[derive(Clone)]
    pub struct PyVerdict {
        inner: gate::Verdict,
    }

    #[pymethods]
    impl PyVerdict {
        #[getter]
        fn action(&self) -> &'static str {
            self.inner.action.as_str()
        }

        #[getter]
        fn code(&self) -> &'static str {
            self.inner.code
        }

        #[getter]
        fn reason(&self) -> &str {
            &self.inner.reason
        }

        /// True when the caller may ask the risk decider about this command.
        #[getter]
        fn wants_risk(&self) -> bool {
            self.inner.wants_risk
        }

        fn __repr__(&self) -> String {
            format!(
                "Verdict({}, {})",
                self.inner.action.as_str(),
                self.inner.code
            )
        }
    }

    /// Cap on caller-supplied text entering the parser or gate (defence in
    /// depth for the Python boundary; the grammar's own field limits are
    /// smaller).
    const MAX_INPUT_BYTES: usize = 64 * 1024;
    const MAX_GATE_TEXT_CHARS: usize = 4_096;

    fn check_gate_text(name: &str, value: Option<&str>) -> PyResult<()> {
        if value.is_some_and(|text| text.chars().count() > MAX_GATE_TEXT_CHARS) {
            return Err(PyValueError::new_err(format!(
                "{name} is longer than {MAX_GATE_TEXT_CHARS} characters"
            )));
        }
        Ok(())
    }

    #[pyfunction]
    #[pyo3(signature = (command, *, target_name=None, risk_score=None, context=None))]
    fn gate_check(
        command: PyRef<'_, PyCommand>,
        target_name: Option<&str>,
        risk_score: Option<f32>,
        context: Option<&str>,
    ) -> PyResult<PyVerdict> {
        check_gate_text("target_name", target_name)?;
        check_gate_text("context", context)?;
        Ok(PyVerdict {
            inner: gate::check(&command.inner, target_name, risk_score, context),
        })
    }

    /// A malformed command line: the raw line, a stable code and a message.
    #[pyclass(name = "Rejected")]
    #[derive(Clone)]
    pub struct PyRejected {
        inner: Rejected,
    }

    #[pymethods]
    impl PyRejected {
        #[getter]
        fn raw(&self) -> &str {
            &self.inner.raw
        }

        #[getter]
        fn code(&self) -> &'static str {
            self.inner.code.as_str()
        }

        #[getter]
        fn message(&self) -> &str {
            &self.inner.message
        }

        fn __repr__(&self) -> String {
            format!(
                "Rejected({:?}, {})",
                self.inner.code.as_str(),
                self.inner.message
            )
        }
    }

    /// The outcome of one line: a command, a rejection, or prose (both `None`).
    #[pyclass(name = "Line")]
    #[derive(Clone)]
    pub struct PyLine {
        raw: String,
        command: Option<PyCommand>,
        rejected: Option<PyRejected>,
    }

    #[pymethods]
    impl PyLine {
        /// The line the outcome came from (the canonical line for a command).
        #[getter]
        fn raw(&self) -> &str {
            &self.raw
        }

        #[getter]
        fn command(&self) -> Option<PyCommand> {
            self.command.clone()
        }

        #[getter]
        fn rejected(&self) -> Option<PyRejected> {
            self.rejected.clone()
        }

        /// True for prose, comments and blank lines.
        #[getter]
        fn ignored(&self) -> bool {
            self.command.is_none() && self.rejected.is_none()
        }

        fn __repr__(&self) -> String {
            match (&self.command, &self.rejected) {
                (Some(c), _) => format!("Line(Command({:?}))", c.inner.line()),
                (_, Some(r)) => format!("Line(Rejected({:?}))", r.inner.code.as_str()),
                _ => format!("Line(Ignored({:?}))", self.raw),
            }
        }
    }

    fn put_element(d: &Bound<'_, PyDict>, element: Option<u32>) -> PyResult<bool> {
        match element {
            Some(index) => {
                d.set_item("element", index)?;
                Ok(true)
            }
            None => Ok(false),
        }
    }

    fn put_draw_options(d: &Bound<'_, PyDict>, opts: &DrawOptions) -> PyResult<()> {
        if let Some(id) = &opts.id {
            d.set_item("id", id)?;
        }
        if let Some(color) = &opts.color {
            d.set_item("color", color)?;
        }
        if let Some(icon) = &opts.icon {
            d.set_item("icon", icon)?;
        }
        if let Some(width) = opts.width {
            d.set_item("width", width)?;
        }
        if let Some(speed) = opts.speed {
            d.set_item("speed", speed)?;
        }
        if opts.straight {
            d.set_item("straight", true)?;
        }
        if opts.keep {
            d.set_item("keep", true)?;
        }
        Ok(())
    }

    fn py_line(outcome: Outcome) -> PyLine {
        match outcome {
            Outcome::Command(cmd) => PyLine {
                raw: cmd.line(),
                command: Some(PyCommand { inner: cmd }),
                rejected: None,
            },
            Outcome::Rejected(r) => PyLine {
                raw: r.raw.clone(),
                command: None,
                rejected: Some(PyRejected { inner: r }),
            },
            Outcome::Ignored(raw) => PyLine {
                raw,
                command: None,
                rejected: None,
            },
        }
    }

    /// Parse one line of model output.
    #[pyfunction]
    #[pyo3(signature = (line, *, width=None, height=None, space="pixels"))]
    fn parse_line(
        line: &str,
        width: Option<u32>,
        height: Option<u32>,
        space: &str,
    ) -> PyResult<PyLine> {
        if line.len() > MAX_INPUT_BYTES {
            return Err(PyValueError::new_err(format!(
                "line is longer than {MAX_INPUT_BYTES} bytes"
            )));
        }
        let opts = options_from(width, height, space)?;
        if opts.space == Space::Norm1000 && opts.frame.is_none() {
            return Err(PyValueError::new_err(
                "norm1000 needs the frame width and height",
            ));
        }
        Ok(py_line(commands::parse_line(line, opts)))
    }

    /// Instant commands: a short phrase -> a command, without a model call.
    #[pyfunction]
    #[pyo3(signature = (text, *, width=None, height=None))]
    fn parse_phrase(text: &str, width: Option<u32>, height: Option<u32>) -> Option<PyCommand> {
        commands::parse_phrase(text, width.unwrap_or(0), height.unwrap_or(0))
            .map(|inner| PyCommand { inner })
    }

    /// Feeds streamed model text; each complete line is parsed the moment its
    /// newline arrives.
    #[pyclass(name = "LineParser")]
    pub struct PyLineParser {
        inner: LineParser,
        pending: usize,
    }

    #[pymethods]
    impl PyLineParser {
        #[new]
        #[pyo3(signature = (*, width=None, height=None, space="pixels"))]
        fn new(width: Option<u32>, height: Option<u32>, space: &str) -> PyResult<Self> {
            let opts = options_from(width, height, space)?;
            let inner = LineParser::new(opts).map_err(|e| PyValueError::new_err(e.to_string()))?;
            Ok(Self { inner, pending: 0 })
        }

        /// Feed a chunk of text; returns the outcomes of the lines it completed.
        fn feed(&mut self, chunk: &str) -> PyResult<Vec<PyLine>> {
            if chunk.len() > MAX_INPUT_BYTES
                || self.pending.saturating_add(chunk.len()) > MAX_INPUT_BYTES
            {
                return Err(PyValueError::new_err(format!(
                    "streamed line buffer is longer than {MAX_INPUT_BYTES} bytes"
                )));
            }
            self.pending = match chunk.rfind('\n') {
                Some(pos) => chunk.len() - pos - 1,
                None => self.pending + chunk.len(),
            };
            Ok(self.inner.feed(chunk).into_iter().map(py_line).collect())
        }

        /// Parse whatever is left (end of stream without a trailing newline).
        fn flush(&mut self) -> Vec<PyLine> {
            self.pending = 0;
            self.inner.flush().into_iter().map(py_line).collect()
        }
    }

    #[pymodule_init]
    fn module_init(m: &Bound<'_, PyModule>) -> PyResult<()> {
        m.add("MAX_TYPE_CHARS", MAX_TYPE_CHARS)?;
        m.add("MAX_WAIT_MS", MAX_WAIT_MS)?;
        m.add("MAX_LABEL_CHARS", MAX_LABEL_CHARS)?;
        m.add("MAX_OPEN_CHARS", MAX_OPEN_CHARS)?;
        m.add("MAX_SAY_CHARS", MAX_SAY_CHARS)?;
        m.add("MAX_POINT_CHARS", MAX_POINT_CHARS)?;
        m.add("MAX_TASK_CHARS", MAX_TASK_CHARS)?;
        m.add("MIN_COPY_PX", MIN_COPY_PX)?;
        m.add("RISK_THRESHOLD", gate::RISK_THRESHOLD)?;
        Ok(())
    }
}
