use crate::control::batch::{ScreenElement, ScreenSnapshot};
use serde_json::{Map, Value, json};

struct SentScreen {
    id: u64,
    orientation: u16,
    screen: ScreenSnapshot,
}

#[derive(Default)]
pub struct ScreenLog {
    last: Option<SentScreen>,
    sent: u64,
}

impl ScreenLog {
    pub fn present(&mut self, screen: &ScreenSnapshot, orientation: u16, full: bool) -> Value {
        self.sent += 1;
        let id = self.sent;
        let mut whole = json!(screen);
        whole["id"] = json!(id);
        let changes = self
            .last
            .as_ref()
            .filter(|last| {
                !full && last.orientation == orientation && last.screen.app == screen.app
            })
            .map(|last| changes(last, screen, id))
            .filter(|changes| changes.to_string().len() <= whole.to_string().len());
        self.last = Some(SentScreen {
            id,
            orientation,
            screen: screen.clone(),
        });
        changes.unwrap_or(whole)
    }

    pub fn forget(&mut self) {
        self.last = None;
    }
}

fn changes(last: &SentScreen, now: &ScreenSnapshot, id: u64) -> Value {
    let mut removed: Vec<&ScreenElement> = last.screen.elements.iter().collect();
    let mut added: Vec<&ScreenElement> = Vec::new();
    for element in &now.elements {
        match removed.iter().position(|old| *old == element) {
            Some(index) => {
                removed.remove(index);
            }
            None => added.push(element),
        }
    }
    let mut changed = Vec::new();
    for same in [same_name, same_place] {
        added.retain(|new| match removed.iter().position(|old| same(old, new)) {
            Some(index) => {
                changed.push(change(removed.remove(index), new));
                false
            }
            None => true,
        });
    }

    let mut out = json!({ "id": id, "changes_since": last.id });
    for (name, list) in [
        ("added", json!(added)),
        ("removed", json!(removed)),
        ("changed", json!(changed)),
    ] {
        if list.as_array().is_some_and(|list| !list.is_empty()) {
            out[name] = list;
        }
    }
    if let Some(path) = &now.screenshot_path {
        out["screenshot_path"] = json!(path);
    }
    out
}

fn same_name(old: &ScreenElement, new: &ScreenElement) -> bool {
    old.kind == new.kind && !old.label.is_empty() && old.label == new.label
}

fn same_place(old: &ScreenElement, new: &ScreenElement) -> bool {
    old.kind == new.kind && old.x.is_some() && (old.x, old.y) == (new.x, new.y)
}

fn change(old: &ScreenElement, new: &ScreenElement) -> Value {
    let (old, mut new) = (json!(old), json!(new));
    let empty = Map::new();
    let old = old.as_object().unwrap_or(&empty);
    let mut was = Map::new();
    for (key, value) in old {
        if new.get(key) != Some(value) {
            was.insert(key.clone(), value.clone());
        }
    }
    for key in new.as_object().into_iter().flat_map(Map::keys) {
        if !old.contains_key(key) {
            was.insert(key.clone(), Value::Null);
        }
    }
    new["was"] = Value::Object(was);
    new
}

#[cfg(test)]
mod tests {
    use super::*;

    fn element(kind: &str, label: &str, y: f64) -> ScreenElement {
        ScreenElement {
            kind: kind.into(),
            label: label.into(),
            x: Some(10.0),
            y: Some(y),
            ..Default::default()
        }
    }

    fn screen(elements: Vec<ScreenElement>) -> ScreenSnapshot {
        ScreenSnapshot {
            elements,
            app: Some(7),
            ..Default::default()
        }
    }

    fn keypad(answer: &str) -> ScreenSnapshot {
        let keys = (0..10).map(|n| element("Button", &n.to_string(), f64::from(n) * 10.0));
        let mut elements = vec![ScreenElement {
            value: Some(answer.into()),
            ..element("Text", "결과", 500.0)
        }];
        elements.extend(keys);
        screen(elements)
    }

    #[test]
    fn only_what_changed_is_sent_after_the_first_screen() {
        let mut log = ScreenLog::default();
        let first = log.present(&keypad("1"), 0, false);
        assert_eq!(first["id"], 1);
        assert_eq!(first["elements"].as_array().unwrap().len(), 11);
        assert!(first.get("changes_since").is_none());

        let mut next = keypad("12");
        next.elements.remove(1);
        next.elements.push(element("Button", "지우기", 300.0));
        assert_eq!(
            log.present(&next, 0, false),
            json!({
                "id": 2,
                "changes_since": 1,
                "added": [{"type": "Button", "label": "지우기", "x": 10.0, "y": 300.0}],
                "removed": [{"type": "Button", "label": "0", "x": 10.0, "y": 0.0}],
                "changed": [{
                    "type": "Text", "label": "결과", "value": "12", "x": 10.0, "y": 500.0,
                    "was": {"value": "1"},
                }],
            })
        );
        assert_eq!(
            log.present(&next, 0, false),
            json!({"id": 3, "changes_since": 2})
        );
    }

    #[test]
    fn a_renamed_element_in_the_same_place_is_a_change() {
        let mut log = ScreenLog::default();
        let mut play = keypad("1");
        play.elements.push(element("Button", "재생", 400.0));
        let mut pause = keypad("1");
        pause.elements.push(element("Button", "일시 정지", 400.0));
        log.present(&play, 0, false);
        let sent = log.present(&pause, 0, false);
        assert_eq!(sent["changed"][0]["label"], "일시 정지");
        assert_eq!(sent["changed"][0]["was"], json!({"label": "재생"}));
        assert!(sent.get("added").is_none() && sent.get("removed").is_none());
    }

    #[test]
    fn a_new_app_a_turned_device_or_a_long_list_sends_everything() {
        let whole = |sent: Value| sent.get("elements").is_some();
        let mut log = ScreenLog::default();
        log.present(&keypad("1"), 0, false);

        let other_app = ScreenSnapshot {
            app: Some(8),
            ..keypad("1")
        };
        assert!(whole(log.present(&other_app, 0, false)));
        assert!(!whole(log.present(&other_app, 0, false)));
        assert!(whole(log.present(&other_app, 90, false)));
        assert!(whole(log.present(&other_app, 90, true)));

        let short = ScreenSnapshot {
            app: Some(8),
            ..screen(vec![element("Text", "끝", 1.0)])
        };
        assert!(whole(log.present(&short, 90, false)));

        log.forget();
        assert!(whole(log.present(&short, 90, false)));
    }
}
