use mobile_call_bridge::control::batch::{
    ActionChannel, BatchAction, BatchError, BatchSpec, ControlDriver, ScreenElement,
    ScreenSnapshot, execute_batch_with_options,
};
use mobile_call_bridge::control::coords::DisplayMetrics;
use mobile_desk_control::input::{Panel, Point};

const COMMAND: u8 = 0xe3;
const V: u8 = 0x19;
const RETURN: u8 = 0x28;

struct Field {
    label: &'static str,
    text: String,
    y: f64,
}

struct Phone {
    display: DisplayMetrics,
    fields: Vec<Field>,
    focus: Option<usize>,
    pasteboard: String,
    command: bool,
    keyboard: bool,
    keyboard_takes_focus: bool,
    taps_give_focus: bool,
    drops_paste: bool,
    formats: bool,
    reports_focus: bool,
    readable: bool,
    taps: usize,
    pastes: usize,
    returns: usize,
}

impl Phone {
    fn new() -> Self {
        let field = |label, y| Field {
            label,
            text: String::new(),
            y,
        };
        Self {
            display: DisplayMetrics {
                display_id: Some(1),
                unique_id: None,
                panel: Panel {
                    width: 1000,
                    height: 1000,
                    rotation: 0,
                },
                native_orientation: 0,
                current_orientation: 0,
                scale_factor: 1.0,
            },
            fields: vec![field("검색", 100.0), field("메모", 700.0)],
            focus: Some(1),
            pasteboard: String::new(),
            command: false,
            keyboard: false,
            keyboard_takes_focus: false,
            taps_give_focus: true,
            drops_paste: false,
            formats: false,
            reports_focus: true,
            readable: true,
            taps: 0,
            pastes: 0,
            returns: 0,
        }
    }

    fn screen(&self) -> ScreenSnapshot {
        let elements = self
            .fields
            .iter()
            .enumerate()
            .map(|(index, field)| ScreenElement {
                kind: "TextField".into(),
                label: field.label.into(),
                value: (!field.text.is_empty()).then(|| field.text.clone()),
                x: Some(500.0),
                y: Some(field.y),
                focused: self.reports_focus && self.focus == Some(index),
                ..Default::default()
            })
            .collect();
        ScreenSnapshot {
            elements,
            screenshot_path: None,
        }
    }

    async fn run(&mut self, actions: Vec<BatchAction>) -> Result<usize, BatchError> {
        let spec = BatchSpec {
            actions,
            return_screen: false,
            include_screenshot: false,
        };
        execute_batch_with_options(self, &spec)
            .await
            .map(|outcome| outcome.executed)
    }
}

impl ControlDriver for Phone {
    fn display(&self) -> &DisplayMetrics {
        &self.display
    }

    async fn prepare_channel(&mut self, channel: ActionChannel) -> Result<(), BatchError> {
        if matches!(channel, ActionChannel::Keyboard | ActionChannel::Paste) && !self.keyboard {
            self.keyboard = true;
            if self.keyboard_takes_focus {
                self.focus = None;
            }
        }
        Ok(())
    }

    async fn open_app(&mut self, _bundle_id: &str, _url: Option<&str>) -> Result<(), BatchError> {
        Ok(())
    }

    async fn touch_contact(&mut self, point: Point, down: bool) -> Result<(), BatchError> {
        if down {
            self.taps += 1;
            let y = f64::from(point.1) / 65535.0 * 1000.0;
            let hit = self.fields.iter().position(|f| (f.y - y).abs() < 20.0);
            if self.taps_give_focus {
                self.focus = hit;
            }
        }
        Ok(())
    }

    async fn key_event(&mut self, usage: u8, down: bool) -> Result<(), BatchError> {
        match (usage, down) {
            (COMMAND, _) => self.command = down,
            (V, true) if self.command => {
                self.pastes += 1;
                if let Some(index) = self.focus.filter(|_| !self.drops_paste) {
                    let text = if self.formats {
                        self.pasteboard.replace('-', " ")
                    } else {
                        self.pasteboard.clone()
                    };
                    self.fields[index].text.push_str(&text);
                }
            }
            (RETURN, true) => self.returns += 1,
            _ => {}
        }
        Ok(())
    }

    async fn set_pasteboard(&mut self, text: &str) -> Result<(), BatchError> {
        self.pasteboard = text.to_owned();
        Ok(())
    }

    async fn sleep_ms(&mut self, _ms: u64) -> Result<(), BatchError> {
        Ok(())
    }

    fn has_screen_reader(&self) -> bool {
        true
    }

    async fn read_screen(&mut self, _screenshot: bool) -> Result<ScreenSnapshot, BatchError> {
        if self.readable {
            Ok(self.screen())
        } else {
            Err(BatchError::Driver("screen read failed".into()))
        }
    }
}

fn type_then_return(text: &str) -> Vec<BatchAction> {
    serde_json::from_value(serde_json::json!([
        { "op": "type", "text": text },
        { "op": "key", "key": "return" }
    ]))
    .unwrap()
}

#[tokio::test]
async fn text_that_shows_in_the_field_lets_the_batch_go_on() {
    let mut phone = Phone::new();
    assert_eq!(phone.run(type_then_return("안녕 하세요")).await, Ok(2));
    assert_eq!(phone.fields[1].text, "안녕 하세요");
    assert_eq!((phone.pastes, phone.returns, phone.taps), (1, 1, 0));
}

#[tokio::test]
async fn text_that_does_not_show_stops_before_return() {
    let mut phone = Phone::new();
    phone.drops_paste = true;
    let err = phone.run(type_then_return("안녕")).await.unwrap_err();
    let payload = err.failure_payload();
    assert_eq!(payload["error"], "text_unconfirmed");
    assert_eq!(payload["delivery_uncertain"], true);
    assert_eq!(payload["executed"], 0);
    assert_eq!(payload["screen"]["elements"][1]["focused"], true);
    assert_eq!((phone.pastes, phone.returns), (1, 0));
}

#[tokio::test]
async fn the_same_text_elsewhere_on_the_screen_confirms_nothing() {
    let mut phone = Phone::new();
    phone.drops_paste = true;
    phone.fields[0].text = "안녕".into();
    assert!(matches!(
        phone.run(type_then_return("안녕")).await,
        Err(BatchError::TextUnconfirmed { .. })
    ));
}

#[tokio::test]
async fn a_field_that_formats_its_text_is_confirmed_by_the_change() {
    let mut phone = Phone::new();
    phone.formats = true;
    assert_eq!(phone.run(type_then_return("010-1234")).await, Ok(2));
}

#[tokio::test]
async fn an_app_that_reports_no_focus_is_confirmed_by_its_text() {
    let mut phone = Phone::new();
    phone.reports_focus = false;
    assert_eq!(phone.run(type_then_return("안녕")).await, Ok(2));
    assert_eq!(phone.taps, 0);
}

#[tokio::test]
async fn focus_lost_to_the_keyboard_is_given_back_once() {
    let mut phone = Phone::new();
    phone.keyboard_takes_focus = true;
    assert_eq!(phone.run(type_then_return("안녕")).await, Ok(2));
    assert_eq!(phone.fields[1].text, "안녕");
    assert_eq!((phone.taps, phone.pastes), (1, 1));
}

#[tokio::test]
async fn focus_that_does_not_come_back_types_nothing() {
    let mut phone = Phone::new();
    phone.keyboard_takes_focus = true;
    phone.taps_give_focus = false;
    let err = phone.run(type_then_return("안녕")).await.unwrap_err();
    assert_eq!(err.failure_payload()["delivery_uncertain"], false);
    assert_eq!((phone.taps, phone.pastes, phone.returns), (1, 0, 0));
}

#[tokio::test]
async fn two_fields_that_look_alike_are_not_tapped() {
    let mut phone = Phone::new();
    phone.keyboard_takes_focus = true;
    phone.fields[0].label = "메모";
    assert!(phone.run(type_then_return("안녕")).await.is_err());
    assert_eq!((phone.taps, phone.pastes), (0, 0));
}

#[tokio::test]
async fn typing_still_works_when_the_screen_cannot_be_read() {
    let mut phone = Phone::new();
    phone.readable = false;
    assert_eq!(phone.run(type_then_return("안녕")).await, Ok(2));
}
