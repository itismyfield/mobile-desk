use mobile_call_bridge::control::batch::{
    BatchAction, BatchError, BatchSpec, execute_batch_with_options,
};

#[path = "support/phone.rs"]
mod phone;
use phone::{FakePhone, RETURN, Read, V, element, screen};

async fn run(phone: &mut FakePhone, actions: Vec<BatchAction>) -> Result<usize, BatchError> {
    let spec = BatchSpec {
        actions,
        return_screen: false,
        include_screenshot: false,
    };
    execute_batch_with_options(phone, &spec)
        .await
        .map(|outcome| outcome.executed)
}

fn did(phone: &FakePhone) -> (usize, usize, usize) {
    let state = phone.state();
    (state.taps(), state.presses(V), state.presses(RETURN))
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
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    assert_eq!(
        run(&mut phone, type_then_return("안녕 하세요")).await,
        Ok(2)
    );
    assert_eq!(phone.state().fields[1].text, "안녕 하세요");
    assert_eq!(did(&phone), (0, 1, 1));
}

#[tokio::test]
async fn text_that_does_not_show_stops_before_return() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().drops_paste = true;
    let err = run(&mut phone, type_then_return("안녕")).await.unwrap_err();
    let payload = err.failure_payload();
    assert_eq!(payload["error"], "text_unconfirmed");
    assert_eq!(payload["delivery_uncertain"], true);
    assert_eq!(payload["executed"], 0);
    assert_eq!(payload["screen"]["elements"][1]["focused"], true);
    assert_eq!(did(&phone), (0, 1, 0));
}

#[tokio::test]
async fn the_same_text_elsewhere_on_the_screen_confirms_nothing() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().drops_paste = true;
    phone.state().fields[0].text = "안녕".into();
    assert!(matches!(
        run(&mut phone, type_then_return("안녕")).await,
        Err(BatchError::TextUnconfirmed { .. })
    ));
}

#[tokio::test]
async fn a_field_that_formats_its_text_is_confirmed_by_the_change() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().formats = true;
    assert_eq!(run(&mut phone, type_then_return("010-1234")).await, Ok(2));
}

#[tokio::test]
async fn an_app_that_reports_no_focus_is_confirmed_by_its_text() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().reports_focus = false;
    assert_eq!(run(&mut phone, type_then_return("안녕")).await, Ok(2));
    assert_eq!(phone.state().taps(), 0);
}

#[tokio::test]
async fn focus_lost_to_the_keyboard_is_given_back_once() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().keyboard_takes_focus = true;
    assert_eq!(run(&mut phone, type_then_return("안녕")).await, Ok(2));
    assert_eq!(phone.state().fields[1].text, "안녕");
    assert_eq!(did(&phone), (1, 1, 1));
}

#[tokio::test]
async fn focus_that_does_not_come_back_types_nothing() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().keyboard_takes_focus = true;
    phone.state().taps_give_focus = false;
    let err = run(&mut phone, type_then_return("안녕")).await.unwrap_err();
    assert_eq!(err.failure_payload()["delivery_uncertain"], false);
    assert_eq!(did(&phone), (1, 0, 0));
}

#[tokio::test]
async fn two_fields_that_look_alike_are_not_tapped() {
    let mut phone = FakePhone::with_fields(["메모", "메모"]);
    phone.state().keyboard_takes_focus = true;
    assert!(run(&mut phone, type_then_return("안녕")).await.is_err());
    assert_eq!(did(&phone), (0, 0, 0));
}

#[tokio::test]
async fn typing_still_works_when_the_screen_cannot_be_read() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().readable = false;
    assert_eq!(run(&mut phone, type_then_return("안녕")).await, Ok(2));
}

#[tokio::test]
async fn typing_goes_on_in_an_app_that_shows_no_field() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().last_read = Some(screen(vec![element("Image", "문서", 500.0, 500.0)]));
    assert_eq!(run(&mut phone, type_then_return("안녕")).await, Ok(2));
    assert_eq!(did(&phone), (0, 1, 1));
}

#[tokio::test]
async fn a_field_that_shows_up_empty_after_typing_stops_before_return() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    let drawn = screen(vec![element("Image", "문서", 500.0, 500.0)]);
    let opened = screen(vec![element("SearchField", "검색", 500.0, 100.0)]);
    phone.state().reads = [Read::Screen(drawn), Read::Screen(opened)].into();
    assert!(matches!(
        run(&mut phone, type_then_return("안녕")).await,
        Err(BatchError::TextUnconfirmed { .. })
    ));
    assert_eq!(did(&phone), (0, 1, 0));
}
