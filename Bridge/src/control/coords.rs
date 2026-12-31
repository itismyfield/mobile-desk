use mobile_desk_control::input::{Panel, Point};
use plist::Value;
use serde::{Deserialize, Serialize};
use std::fmt;

#[derive(Debug, Clone, PartialEq)]
pub enum CoordsError {
    InvalidDisplay(String),
    InvalidPoint(String),
}

impl fmt::Display for CoordsError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidDisplay(msg) => write!(f, "invalid display info: {msg}"),
            Self::InvalidPoint(msg) => write!(f, "invalid coordinate: {msg}"),
        }
    }
}

impl std::error::Error for CoordsError {}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplayMetrics {
    pub display_id: Option<u64>,
    pub unique_id: Option<String>,
    pub panel: Panel,
    pub native_orientation: u16,
    pub current_orientation: u16,
    pub scale_factor: f64,
}

impl DisplayMetrics {
    pub fn displayed_pixels(&self) -> Result<(u16, u16), CoordsError> {
        self.panel.point(0.0, 0.0).map_err(|_| {
            CoordsError::InvalidDisplay("invalid panel dimensions or rotation".into())
        })?;
        Ok(if matches!(self.current_orientation, 90 | 270) {
            (self.panel.height, self.panel.width)
        } else {
            (self.panel.width, self.panel.height)
        })
    }

    pub fn displayed_points(&self) -> Result<(f64, f64), CoordsError> {
        if !self.scale_factor.is_finite() || self.scale_factor <= 0.0 {
            return Err(CoordsError::InvalidDisplay("invalid scaleFactor".into()));
        }
        let (pw, ph) = self.displayed_pixels()?;
        Ok((
            f64::from(pw) / self.scale_factor,
            f64::from(ph) / self.scale_factor,
        ))
    }

    pub fn normalize_display_point(&self, x: f64, y: f64) -> Result<(f64, f64), CoordsError> {
        if !x.is_finite() || !y.is_finite() {
            return Err(CoordsError::InvalidPoint("non-finite coordinate".into()));
        }
        let (w, h) = self.displayed_points()?;
        if x < 0.0 || y < 0.0 || x > w || y > h {
            return Err(CoordsError::InvalidPoint(format!(
                "point ({x}, {y}) outside displayed bounds ({w}, {h})"
            )));
        }
        Ok((x / w, y / h))
    }

    pub fn map_display_point(&self, x: f64, y: f64) -> Result<Point, CoordsError> {
        let (nx, ny) = self.normalize_display_point(x, y)?;
        self.map_normalized(nx, ny)
    }

    pub fn map_normalized(&self, nx: f64, ny: f64) -> Result<Point, CoordsError> {
        self.panel
            .point(nx, ny)
            .map_err(|_| CoordsError::InvalidPoint(format!("normalized ({nx}, {ny}) out of range")))
    }
}

fn parse_dimension(value: &Value) -> Result<u16, CoordsError> {
    if let Some(n) = value.as_real() {
        let rounded = n.round();
        if n.is_finite() && (1.0..=f64::from(u16::MAX)).contains(&rounded) {
            return Ok(rounded as u16);
        }
        return Err(CoordsError::InvalidDisplay("dimension out of range".into()));
    }
    value
        .as_unsigned_integer()
        .and_then(|n| u16::try_from(n).ok())
        .filter(|n| *n > 0)
        .ok_or_else(|| CoordsError::InvalidDisplay("missing or zero dimension".into()))
}

fn parse_orientation(value: &Value) -> Result<u16, CoordsError> {
    match value.as_string() {
        Some("rot0") => Ok(0),
        Some("rot90") => Ok(90),
        Some("rot180") => Ok(180),
        Some("rot270") => Ok(270),
        _ => match value.as_unsigned_integer() {
            Some(angle @ (0 | 90 | 180 | 270)) => Ok(angle as u16),
            _ => Err(CoordsError::InvalidDisplay(
                "unsupported orientation".into(),
            )),
        },
    }
}

fn parse_scale(value: &Value) -> Result<f64, CoordsError> {
    if let Some(n) = value.as_real() {
        if n.is_finite() && n > 0.0 && n <= 16.0 {
            return Ok(n);
        }
        return Err(CoordsError::InvalidDisplay(
            "scaleFactor out of range".into(),
        ));
    }
    if let Some(n) = value.as_unsigned_integer() {
        if n > 0 && n <= 16 {
            return Ok(n as f64);
        }
        return Err(CoordsError::InvalidDisplay(
            "scaleFactor out of range".into(),
        ));
    }
    Err(CoordsError::InvalidDisplay(
        "invalid scaleFactor type".into(),
    ))
}

pub fn parse_display_info(output: &Value) -> Result<DisplayMetrics, CoordsError> {
    let screens = output
        .as_dictionary()
        .and_then(|d| d.get("displays"))
        .and_then(Value::as_array)
        .ok_or_else(|| CoordsError::InvalidDisplay("missing displays array".into()))?;
    let screen = screens
        .iter()
        .filter_map(Value::as_dictionary)
        .filter(|d| matches!(d.get("external"), None | Some(Value::Boolean(false))))
        .min_by_key(|d| {
            if d.get("active").and_then(Value::as_boolean) == Some(true) {
                0
            } else if d.get("primary").and_then(Value::as_boolean) == Some(true) {
                1
            } else {
                2
            }
        })
        .ok_or_else(|| CoordsError::InvalidDisplay("no internal display found".into()))?;
    let unique_id = screen
        .get("uniqueId")
        .map(|value| {
            value
                .as_string()
                .filter(|id| !id.trim().is_empty() && !id.chars().any(char::is_control))
                .map(str::to_owned)
                .ok_or_else(|| CoordsError::InvalidDisplay("invalid uniqueId".into()))
        })
        .transpose()?;
    let size = screen
        .get("nativeSize")
        .or_else(|| screen.get("currentMode")?.as_dictionary()?.get("size"))
        .ok_or_else(|| CoordsError::InvalidDisplay("missing nativeSize".into()))?;
    let (width, height) = match size {
        Value::Array(a) if a.len() == 2 => (parse_dimension(&a[0])?, parse_dimension(&a[1])?),
        Value::Dictionary(d) => (
            parse_dimension(
                d.get("width")
                    .ok_or_else(|| CoordsError::InvalidDisplay("missing width".into()))?,
            )?,
            parse_dimension(
                d.get("height")
                    .ok_or_else(|| CoordsError::InvalidDisplay("missing height".into()))?,
            )?,
        ),
        _ => {
            return Err(CoordsError::InvalidDisplay(
                "invalid nativeSize shape".into(),
            ));
        }
    };
    let native_orientation = screen
        .get("nativeOrientation")
        .map(parse_orientation)
        .transpose()?
        .unwrap_or(0);
    let current_orientation = parse_orientation(
        screen
            .get("currentOrientation")
            .ok_or_else(|| CoordsError::InvalidDisplay("missing currentOrientation".into()))?,
    )?;
    let scale_raw = screen
        .get("pointScale")
        .or_else(|| {
            screen
                .get("currentMode")
                .and_then(Value::as_dictionary)
                .and_then(|m| m.get("preferredUIScale").or_else(|| m.get("scaleFactor")))
        })
        .or_else(|| screen.get("scaleFactor"))
        .or_else(|| screen.get("scale"))
        .ok_or_else(|| CoordsError::InvalidDisplay("missing scaleFactor".into()))?;
    let scale_factor = parse_scale(scale_raw)?;
    let panel = Panel {
        width,
        height,
        rotation: (native_orientation + current_orientation) % 360,
    };
    panel
        .displayed_size()
        .map_err(|_| CoordsError::InvalidDisplay("invalid panel".into()))?;
    Ok(DisplayMetrics {
        display_id: screen.get("displayId").and_then(Value::as_unsigned_integer),
        unique_id,
        panel,
        native_orientation,
        current_orientation,
        scale_factor,
    })
}
