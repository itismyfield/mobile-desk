use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_FIXED_SIGNING, EcdsaKeyPair, KeyPair};
use serde_json::json;
use uuid::Uuid;

pub const PUBLIC_ORIGIN: &str = "https://bridge.example.ts.net:8446";

pub struct DeviceSigner {
    key_pair: EcdsaKeyPair,
    x: String,
    y: String,
}

impl DeviceSigner {
    pub fn generate() -> Self {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let key_pair =
            EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, pkcs8.as_ref(), &rng)
                .unwrap();
        let (x, y) = {
            let pub_bytes = key_pair.public_key().as_ref();
            assert_eq!(pub_bytes.len(), 65);
            assert_eq!(pub_bytes[0], 4);
            (
                URL_SAFE_NO_PAD.encode(&pub_bytes[1..33]),
                URL_SAFE_NO_PAD.encode(&pub_bytes[33..65]),
            )
        };
        Self { key_pair, x, y }
    }

    pub fn proof(&self, method: &str, path: &str, iat: i64, jti: Uuid) -> String {
        let header_json = json!({
            "typ": "dpop+jwt",
            "alg": "ES256",
            "jwk": {
                "kty": "EC",
                "crv": "P-256",
                "x": self.x,
                "y": self.y,
            }
        });
        let claims_json = json!({
            "htm": method,
            "htu": format!("{PUBLIC_ORIGIN}{path}"),
            "iat": iat,
            "jti": jti,
        });
        let h = URL_SAFE_NO_PAD.encode(serde_json::to_vec(&header_json).unwrap());
        let c = URL_SAFE_NO_PAD.encode(serde_json::to_vec(&claims_json).unwrap());
        let signing_input = format!("{h}.{c}");
        let rng = SystemRandom::new();
        let sig = self.key_pair.sign(&rng, signing_input.as_bytes()).unwrap();
        format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(sig.as_ref()))
    }
}
