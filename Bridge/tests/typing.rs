use mobile_call_bridge::control::batch::{
    BatchAction, BatchError, BatchSpec, ScreenSnapshot, execute_batch_with_options,
};
use mobile_desk_control::typing::{
    KEYBOARD_COMEBACK_LIMIT_MS, KEYBOARD_COMEBACK_POLL_MS, KeyboardWaitOutcome,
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

fn chat_screen(text: &str, focused: bool, keyboard: bool) -> ScreenSnapshot {
    let y = if keyboard { 450.0 } else { 750.0 };
    let mut field = element("TextField", "메시지", 400.0, y);
    field.value = (!text.is_empty()).then(|| text.to_owned());
    field.focused = focused;
    let mut elements = vec![field, element("Button", "보내기", 900.0, y)];
    if keyboard {
        elements.push(element("Key", "ㅂ", 100.0, 800.0));
    }
    screen(elements)
}

#[tokio::test]
async fn waits_for_the_on_screen_keyboard_to_return_before_tapping_send() {
    for op in ["type", "paste"] {
        let mut phone = FakePhone::with_fields(["검색", "메모"]);
        let before = chat_screen("", true, true);
        let attached_hidden = chat_screen("", true, false);
        let hidden = chat_screen("안녕", true, false);
        let returned = chat_screen("안녕", true, true);
        phone.state().reads = [
            Read::Screen(before),
            Read::Screen(attached_hidden),
            Read::Screen(hidden.clone()),
            Read::Screen(hidden.clone()),
            Read::Screen(hidden),
            Read::Screen(returned),
        ]
        .into();
        let spec = BatchSpec {
            actions: serde_json::from_value(serde_json::json!([
                { "op": op, "text": "안녕" },
                { "op": "tap_text", "text": "보내기" }
            ]))
            .unwrap(),
            return_screen: false,
            include_screenshot: false,
        };
        let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
        assert_eq!(outcome.executed, 2);
        let expected = phone
            .state()
            .display
            .map_display_point(900.0, 450.0)
            .unwrap();
        assert_eq!(phone.state().tapped(), vec![expected]);
        assert_eq!(outcome.typing_timings.len(), 1);
        let timing = outcome.typing_timings[0];
        assert_eq!(timing.index, 0);
        assert!(timing.timings.confirm_ms >= 150);
        assert_eq!(
            timing.timings.keyboard_wait_ms,
            3 * KEYBOARD_COMEBACK_POLL_MS
        );
        assert_eq!(timing.timings.keyboard_wait, KeyboardWaitOutcome::Returned);
        assert!(!timing.timings.needs_fresh_read);
    }
}

#[tokio::test]
async fn waits_for_the_on_screen_keyboard_after_a_tap_that_opens_the_field() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    let initial = chat_screen("", false, false);
    let focused_opening = chat_screen("", true, false);
    let typed_hidden = chat_screen("안녕", true, false);
    let returned = chat_screen("안녕", true, true);
    phone.state().reads = [
        Read::Screen(initial),
        Read::Screen(focused_opening.clone()),
        Read::Screen(focused_opening),
        Read::Screen(typed_hidden.clone()),
        Read::Screen(typed_hidden.clone()),
        Read::Screen(typed_hidden),
        Read::Screen(returned),
    ]
    .into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "tap_text", "text": "메시지" },
            { "op": "type", "text": "안녕" }
        ]))
        .unwrap(),
        return_screen: true,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
    assert!(outcome.settled);
    let send = outcome
        .screen
        .unwrap()
        .elements
        .into_iter()
        .find(|el| el.label == "보내기")
        .unwrap();
    assert_eq!(send.y, Some(450.0));
    assert_eq!(outcome.typing_timings.len(), 1);
    let timing = outcome.typing_timings[0];
    assert_eq!(timing.index, 1);
    assert_eq!(timing.timings.keyboard_wait, KeyboardWaitOutcome::Returned);
    assert_eq!(
        timing.timings.keyboard_wait_ms,
        3 * KEYBOARD_COMEBACK_POLL_MS
    );
    assert!(!timing.timings.needs_fresh_read);
}

#[tokio::test]
async fn timeout_waiting_for_keyboard_marks_screen_for_fresh_read_before_next_tap() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    let before = chat_screen("", true, true);
    let attached_hidden = chat_screen("", true, false);
    let hidden = chat_screen("안녕", true, false);
    let returned_late = chat_screen("안녕", true, true);
    let mut reads = vec![Read::Screen(before), Read::Screen(attached_hidden)];
    for _ in 0..13 {
        reads.push(Read::Screen(hidden.clone()));
    }
    reads.push(Read::Screen(returned_late));
    phone.state().reads = reads.into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "type", "text": "안녕" },
            { "op": "tap_text", "text": "보내기", "same_screen": true }
        ]))
        .unwrap(),
        return_screen: false,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
    assert_eq!(outcome.executed, 2);
    let expected = phone
        .state()
        .display
        .map_display_point(900.0, 450.0)
        .unwrap();
    assert_eq!(phone.state().tapped(), vec![expected]);
    let timing = outcome.typing_timings[0];
    assert_eq!(timing.timings.keyboard_wait, KeyboardWaitOutcome::TimedOut);
    assert_eq!(timing.timings.keyboard_wait_ms, KEYBOARD_COMEBACK_LIMIT_MS);
    assert!(timing.timings.needs_fresh_read);

    let mut unsettled_phone = FakePhone::with_fields(["검색", "메모"]);
    let mut reads = vec![
        Read::Screen(chat_screen("", true, true)),
        Read::Screen(chat_screen("", true, false)),
    ];
    for _ in 0..14 {
        reads.push(Read::Screen(hidden.clone()));
    }
    unsettled_phone.state().reads = reads.into();
    let trailing_spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([{ "op": "type", "text": "안녕" }]))
            .unwrap(),
        return_screen: true,
        include_screenshot: false,
    };
    let trailing = execute_batch_with_options(&mut unsettled_phone, &trailing_spec)
        .await
        .unwrap();
    assert!(!trailing.settled);
    assert!(trailing.typing_timings[0].timings.needs_fresh_read);
}

#[tokio::test]
async fn unreadable_screen_during_keyboard_wait_triggers_fresh_read_before_next_tap() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    let before = chat_screen("", true, true);
    let attached_hidden = chat_screen("", true, false);
    let hidden = chat_screen("안녕", true, false);
    let returned = chat_screen("안녕", true, true);
    phone.state().reads = [
        Read::Screen(before),
        Read::Screen(attached_hidden),
        Read::Screen(hidden),
        Read::Fail("ax temporarily busy"),
        Read::Screen(returned),
    ]
    .into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "type", "text": "안녕" },
            { "op": "tap_text", "text": "보내기", "same_screen": true }
        ]))
        .unwrap(),
        return_screen: false,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
    assert_eq!(outcome.executed, 2);
    let expected = phone
        .state()
        .display
        .map_display_point(900.0, 450.0)
        .unwrap();
    assert_eq!(phone.state().tapped(), vec![expected]);
    let timing = outcome.typing_timings[0].timings;
    assert_eq!(timing.keyboard_wait, KeyboardWaitOutcome::Unreadable);
    assert!(timing.needs_fresh_read);
}

#[tokio::test]
async fn skips_keyboard_wait_for_hardware_keyboard_and_omits_text_and_labels_from_timings() {
    let secret_text = "비밀-토큰-9876";
    let field_label = "비밀필드-메시지";
    let button_label = "비밀라벨-보내기";
    let make = |value: Option<&str>| {
        let mut field = element("TextField", field_label, 400.0, 750.0);
        field.value = value.map(str::to_owned);
        field.focused = true;
        screen(vec![field, element("Button", button_label, 900.0, 750.0)])
    };

    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    phone.state().reads = [
        Read::Screen(make(None)),
        Read::Screen(make(None)),
        Read::Screen(make(Some(secret_text))),
    ]
    .into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "type", "text": secret_text },
            { "op": "tap_text", "text": button_label }
        ]))
        .unwrap(),
        return_screen: false,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
    assert_eq!(outcome.executed, 2);
    let timing = outcome.typing_timings[0].timings;
    assert_eq!(timing.keyboard_wait, KeyboardWaitOutcome::Skipped);
    assert_eq!(timing.keyboard_wait_ms, 0);
    assert!(!timing.needs_fresh_read);
    assert!(!phone.state().sleeps().contains(&KEYBOARD_COMEBACK_POLL_MS));
    let raw_timings = serde_json::to_string(&outcome.typing_timings).unwrap();
    assert!(raw_timings.contains("\"attach_ms\""));
    assert!(raw_timings.contains("\"type_ms\""));
    assert!(raw_timings.contains("\"confirm_ms\""));
    assert!(raw_timings.contains("\"keyboard_wait_ms\""));
    assert!(!raw_timings.contains(secret_text));
    assert!(!raw_timings.contains(field_label));
    assert!(!raw_timings.contains(button_label));

    let mut hw_tap_phone = FakePhone::with_fields(["검색", "메모"]);
    let spec_after_hw_tap = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "tap_text", "text": "검색" },
            { "op": "type", "text": "안녕" }
        ]))
        .unwrap(),
        return_screen: false,
        include_screenshot: false,
    };
    let hw_outcome = execute_batch_with_options(&mut hw_tap_phone, &spec_after_hw_tap)
        .await
        .unwrap();
    assert_eq!(
        hw_outcome.typing_timings[0].timings.keyboard_wait,
        KeyboardWaitOutcome::Skipped
    );
    assert_eq!(hw_outcome.typing_timings[0].timings.keyboard_wait_ms, 0);
}

#[tokio::test]
async fn stops_keyboard_wait_when_focus_leaves_the_field() {
    let mut immediate = FakePhone::with_fields(["검색", "메모"]);
    let before = chat_screen("", true, true);
    let attached_hidden = chat_screen("", true, false);
    let submitted = screen(vec![
        element("Text", "안녕", 400.0, 200.0),
        element("Button", "확인", 500.0, 500.0),
    ]);
    immediate.state().reads = [
        Read::Screen(before.clone()),
        Read::Screen(attached_hidden.clone()),
        Read::Screen(submitted),
    ]
    .into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([{ "op": "type", "text": "안녕" }]))
            .unwrap(),
        return_screen: true,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut immediate, &spec)
        .await
        .unwrap();
    assert!(outcome.settled);
    assert_eq!(
        outcome.typing_timings[0].timings.keyboard_wait,
        KeyboardWaitOutcome::FocusLeft
    );
    assert_eq!(outcome.typing_timings[0].timings.keyboard_wait_ms, 0);
    assert!(
        !immediate
            .state()
            .sleeps()
            .contains(&KEYBOARD_COMEBACK_POLL_MS)
    );

    let mut delayed = FakePhone::with_fields(["검색", "메모"]);
    let still_focused = chat_screen("안녕", true, false);
    let unfocused = chat_screen("안녕", false, false);
    delayed.state().reads = [
        Read::Screen(before),
        Read::Screen(attached_hidden),
        Read::Screen(still_focused.clone()),
        Read::Screen(still_focused),
        Read::Screen(unfocused),
    ]
    .into();
    let delayed_outcome = execute_batch_with_options(&mut delayed, &spec)
        .await
        .unwrap();
    assert!(delayed_outcome.settled);
    assert_eq!(
        delayed_outcome.typing_timings[0].timings.keyboard_wait,
        KeyboardWaitOutcome::FocusLeft
    );
    assert_eq!(
        delayed_outcome.typing_timings[0].timings.keyboard_wait_ms,
        2 * KEYBOARD_COMEBACK_POLL_MS
    );
    assert!(!delayed_outcome.typing_timings[0].timings.needs_fresh_read);
}

#[tokio::test]
async fn timeout_waiting_for_keyboard_re_reads_before_coordinate_tap() {
    for (actions, expected_taps) in [
        (
            serde_json::json!([
                { "op": "type", "text": "안녕" },
                { "op": "tap", "x": 900.0, "y": 450.0 }
            ]),
            1,
        ),
        (
            serde_json::json!([
                { "op": "type", "text": "안녕" },
                { "op": "wait", "ms": 100 },
                { "op": "tap", "x": 900.0, "y": 450.0 }
            ]),
            1,
        ),
        (
            serde_json::json!([
                { "op": "type", "text": "안녕" },
                { "op": "tap", "x": 900.0, "y": 450.0 },
                { "op": "tap", "x": 900.0, "y": 450.0 }
            ]),
            2,
        ),
    ] {
        let mut phone = FakePhone::with_fields(["검색", "메모"]);
        let before = chat_screen("", true, true);
        let attached_hidden = chat_screen("", true, false);
        let hidden = chat_screen("안녕", true, false);
        let returned_late = chat_screen("안녕", true, true);
        let mut reads = vec![Read::Screen(before), Read::Screen(attached_hidden)];
        for _ in 0..13 {
            reads.push(Read::Screen(hidden.clone()));
        }
        reads.push(Read::Screen(returned_late));
        phone.state().reads = reads.into();
        let spec = BatchSpec {
            actions: serde_json::from_value(actions).unwrap(),
            return_screen: false,
            include_screenshot: false,
        };
        let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
        assert_eq!(outcome.executed, spec.actions.len());
        let timing = outcome.typing_timings[0].timings;
        assert_eq!(timing.keyboard_wait, KeyboardWaitOutcome::TimedOut);
        assert!(timing.needs_fresh_read);
        assert!(phone.state().reads.is_empty());
        assert_eq!(phone.state().screen_reads, 16);
        assert_eq!(phone.state().taps(), expected_taps);
    }
}

#[tokio::test]
async fn unreadable_screen_during_keyboard_wait_re_reads_before_coordinate_tap() {
    let mut phone = FakePhone::with_fields(["검색", "메모"]);
    let before = chat_screen("", true, true);
    let attached_hidden = chat_screen("", true, false);
    let hidden = chat_screen("안녕", true, false);
    let returned = chat_screen("안녕", true, true);
    phone.state().reads = [
        Read::Screen(before),
        Read::Screen(attached_hidden),
        Read::Screen(hidden),
        Read::Fail("ax temporarily busy"),
        Read::Screen(returned),
    ]
    .into();
    let spec = BatchSpec {
        actions: serde_json::from_value(serde_json::json!([
            { "op": "type", "text": "안녕" },
            { "op": "tap", "x": 900.0, "y": 450.0 }
        ]))
        .unwrap(),
        return_screen: false,
        include_screenshot: false,
    };
    let outcome = execute_batch_with_options(&mut phone, &spec).await.unwrap();
    assert_eq!(outcome.executed, 2);
    let timing = outcome.typing_timings[0].timings;
    assert_eq!(timing.keyboard_wait, KeyboardWaitOutcome::Unreadable);
    assert!(timing.needs_fresh_read);
    assert!(phone.state().reads.is_empty());
    assert_eq!(phone.state().screen_reads, 5);
    assert_eq!(phone.state().taps(), 1);
}
