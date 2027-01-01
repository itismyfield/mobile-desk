const HOUR: &[&str] = &["시간", "hours", "hour", "hrs", "hr", "h"];
const MINUTE: &[&str] = &["분", "minutes", "minute", "mins", "min", "m"];
const SECOND: &[&str] = &["초", "seconds", "second", "secs", "sec", "s"];
const FASTEST_PLAYBACK: u64 = 2;
const ONE_TICK_MS: u64 = 1_000;

pub fn only_time_passed(old: &str, new: &str, apart_ms: u64) -> bool {
    if old == new {
        return true;
    }
    let (old_words, old_times) = split_times(old);
    let (new_words, new_times) = split_times(new);
    let limit_ms = apart_ms * FASTEST_PLAYBACK + ONE_TICK_MS;
    old_words == new_words
        && old_times
            .iter()
            .zip(&new_times)
            .all(|(old, new)| old.abs_diff(*new) <= limit_ms)
}

fn split_times(text: &str) -> (Vec<&str>, Vec<u64>) {
    let (mut words, mut times) = (Vec::new(), Vec::new());
    let (mut word_start, mut at) = (0, 0);
    while let Some(c) = text[at..].chars().next() {
        let here = &text[at..];
        if !c.is_ascii_digit() {
            at += c.len_utf8();
        } else if let Some((ms, rest)) = clock(here).or_else(|| spelled_out(here)) {
            words.push(&text[word_start..at]);
            times.push(ms);
            at = text.len() - rest.len();
            word_start = at;
        } else {
            at += number_len(here);
        }
    }
    words.push(&text[word_start..]);
    (words, times)
}

fn clock(text: &str) -> Option<(u64, &str)> {
    let (first, mut rest) = digits(text)?;
    let mut seconds = first.parse::<u64>().ok()?;
    let mut groups = 1;
    while let Some((group, after)) = rest.strip_prefix(':').and_then(digits) {
        let value = group.parse::<u64>().ok()?;
        if group.len() != 2 || value >= 60 {
            return None;
        }
        seconds = seconds * 60 + value;
        groups += 1;
        rest = after;
    }
    let (fraction_ms, rest) = fraction(rest);
    let ends_here = number_len(rest) == 0;
    (first.len() <= 3 && (2..=3).contains(&groups) && ends_here)
        .then_some((seconds * 1_000 + fraction_ms, rest))
}

fn spelled_out(text: &str) -> Option<(u64, &str)> {
    let mut seconds = 0;
    let mut rest = text;
    for (unit, size) in [(HOUR, 3_600), (MINUTE, 60)] {
        if let Some((count, after)) = digits(rest)
            && let Some(after) = strip_unit(after, unit)
        {
            seconds += count.parse::<u64>().ok()? * size;
            rest = after.trim_start_matches(|c: char| c == ',' || c.is_whitespace());
        }
    }
    let (count, after) = digits(rest)?;
    seconds += count.parse::<u64>().ok()?;
    let (fraction_ms, after) = fraction(after);
    Some((seconds * 1_000 + fraction_ms, strip_unit(after, SECOND)?))
}

fn digits(text: &str) -> Option<(&str, &str)> {
    let end = text
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(text.len());
    (1..=6).contains(&end).then(|| text.split_at(end))
}

fn fraction(text: &str) -> (u64, &str) {
    text.strip_prefix(['.', ','])
        .and_then(digits)
        .filter(|(digits, _)| digits.len() <= 3)
        .and_then(|(digits, rest)| Some((format!("{digits:0<3}").parse().ok()?, rest)))
        .unwrap_or((0, text))
}

fn strip_unit<'a>(text: &'a str, names: &[&str]) -> Option<&'a str> {
    let text = text.trim_start();
    names
        .iter()
        .filter_map(|name| text.strip_prefix(name))
        .find(|rest| !rest.starts_with(|c: char| c.is_ascii_alphanumeric()))
}

fn number_len(text: &str) -> usize {
    let mut after_digit = true;
    let mut end = 0;
    for (at, c) in text.char_indices() {
        if c.is_ascii_digit() {
            after_digit = true;
            end = at + 1;
        } else if after_digit && matches!(c, ':' | '.' | ',') {
            after_digit = false;
        } else {
            break;
        }
    }
    end
}

#[cfg(test)]
mod tests {
    use super::only_time_passed;

    #[test]
    fn clocks_timers_and_playback_positions_only_count_time() {
        for (old, new) in [
            ("0:05", "0:06"),
            ("0:05", "0:04"),
            ("9:59", "10:00"),
            ("59:59", "1:00:00"),
            ("9:41", "9:42"),
            ("오전 9:41:07", "오전 9:41:08"),
            ("00:12.34", "00:12.51"),
            ("00:12,98", "00:13,15"),
            ("1:02 / 4:33", "1:03 / 4:33"),
            ("1:02, -3:31", "1:03, -3:30"),
            ("59초", "1분 0초"),
            ("1시간 2분 3초 남음", "1시간 2분 2초 남음"),
            ("1 minute, 59 seconds", "2 minutes, 0 seconds"),
            ("1m 2s", "1m 3s"),
            ("2.4 sec", "2.6 sec"),
        ] {
            assert!(only_time_passed(old, new, 150), "{old} -> {new}");
        }
    }

    #[test]
    fn any_other_number_is_a_change() {
        for (old, new) in [
            ("1,200원", "1,201원"),
            ("$12.05", "$12.06"),
            ("3개", "4개"),
            ("3", "4"),
            ("45%", "46%"),
            ("2:1", "2:2"),
            ("1.2.3", "1.2.4"),
            ("10:99", "10:98"),
            ("2027:01:15", "2027:01:16"),
            ("01:02:03:04", "01:02:03:05"),
            ("5분", "6분"),
            ("5 stars", "6 stars"),
            ("댓글 3 · 1:02", "댓글 4 · 1:03"),
            ("재생 1:02", "일시 정지 1:03"),
            ("1:02", "1:02 / 4:33"),
        ] {
            assert!(!only_time_passed(old, new, 150), "{old} -> {new}");
        }
    }

    #[test]
    fn a_time_that_moved_more_than_the_clock_did_is_a_change() {
        assert!(!only_time_passed("1:00", "1:15", 1_000));
        assert!(!only_time_passed("7:00", "8:00", 1_000));
        assert!(!only_time_passed("0:42", "0:00", 1_000));
        assert!(only_time_passed("1:00", "1:04", 2_000));
        assert!(!only_time_passed("1:00", "1:04", 1_000));
    }
}
