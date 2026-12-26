use chacha20poly1305::{aead::Aead, ChaCha20Poly1305, KeyInit};
use sha2::{Digest, Sha256};
use std::slice;

pub struct Link(ChaCha20Poly1305, u64);
impl Link {
    pub fn new(code: &str, salt: &[u8]) -> Self {
        let k = Sha256::new()
            .chain_update(b"X4CAM/1")
            .chain_update(code.as_bytes())
            .chain_update(salt)
            .finalize();
        Self(ChaCha20Poly1305::new(&k), 0)
    }
    fn nonce(&mut self) -> [u8; 12] {
        let mut n = [0; 12];
        n[4..].copy_from_slice(&self.1.to_be_bytes());
        self.1 += 1;
        n
    }
    pub fn seal(&mut self, b: &[u8]) -> Vec<u8> {
        let n = self.nonce();
        self.0.encrypt((&n).into(), b).unwrap()
    }
    pub fn open(&mut self, b: &[u8]) -> Option<Vec<u8>> {
        let n = self.nonce();
        self.0.decrypt((&n).into(), b).ok()
    }
}
use spake2::{Ed25519Group, Identity, Password, Spake2};
pub type Pending = Spake2<Ed25519Group>;
pub fn begin(pin: &[u8], desktop: bool) -> (Pending, Vec<u8>) {
    let (pwd, a, b) = (
        Password::new(pin),
        Identity::new(b"X4Cam2/desktop"),
        Identity::new(b"X4Cam2/phone"),
    );
    if desktop {
        Pending::start_a(&pwd, &a, &b)
    } else {
        Pending::start_b(&pwd, &a, &b)
    }
}
pub struct Session {
    pub video: Link,
    pub controls: Link,
}
pub fn finish(p: Pending, hello: &[u8]) -> Option<Session> {
    let key = p.finish(hello).ok()?;
    Some(Session {
        video: Link::new("v2:video", &key),
        controls: Link::new("v2:settings", &key),
    })
}
// All pointers owned by the serial iOS capture queue. Every start consumes its pending exchange.
#[no_mangle]
pub unsafe extern "C" fn x4_begin(code: *const u8, hello: *mut u8) -> *mut Pending {
    start_phone(slice::from_raw_parts(code, 6), hello)
}
#[no_mangle]
pub unsafe extern "C" fn x4_resume(secret: *const u8, hello: *mut u8) -> *mut Pending {
    start_phone(slice::from_raw_parts(secret, 32), hello)
}
unsafe fn start_phone(secret: &[u8], hello: *mut u8) -> *mut Pending {
    let (pending, msg) = begin(secret, false);
    assert_eq!(msg.len(), 33);
    hello.copy_from_nonoverlapping(msg.as_ptr(), 33);
    Box::into_raw(Box::new(pending))
}
#[no_mangle]
pub unsafe extern "C" fn x4_cancel(p: *mut Pending) {
    drop(Box::from_raw(p))
}
#[no_mangle]
pub unsafe extern "C" fn x4_start(
    p: *mut Pending,
    request: *const u8,
    settings: *mut u8,
) -> *mut Session {
    let Some(mut s) = finish(*Box::from_raw(p), slice::from_raw_parts(request, 33)) else {
        return std::ptr::null_mut();
    };
    let Some(config) = s.controls.open(slice::from_raw_parts(request.add(33), 20)) else {
        return std::ptr::null_mut();
    };
    settings.copy_from_nonoverlapping(config.as_ptr(), 4);
    Box::into_raw(Box::new(s))
}
// Encrypted fixed-size control packet: flags, focus, temperature, tint, EV, ISO, shutter, reserved.
#[no_mangle]
pub unsafe extern "C" fn x4_control(p: *mut Session, bytes: *const u8, out: *mut u8) -> u8 {
    let Some(cfg) = (*p).controls.open(slice::from_raw_parts(bytes, 32)) else {
        return 0;
    };
    out.copy_from_nonoverlapping(cfg.as_ptr(), 16);
    1
}
#[no_mangle]
pub unsafe extern "C" fn x4_frame(link: *mut Session, src: *const u8, len: usize, out: *mut u8) {
    let v = (*link).video.seal(slice::from_raw_parts(src, len));
    out.copy_from_nonoverlapping((v.len() as u32).to_be_bytes().as_ptr(), 4);
    out.add(4).copy_from_nonoverlapping(v.as_ptr(), v.len())
}
#[no_mangle]
pub unsafe extern "C" fn x4_free(link: *mut Session) {
    drop(Box::from_raw(link))
}
#[test]
fn pairing_and_controls() {
    unsafe {
        for pin in [b"000123", b"912345"] {
            let mut hello = [0; 33];
            let p = x4_begin(b"000123".as_ptr(), hello.as_mut_ptr());
            let (a, mut req) = begin(pin, true);
            let mut client = finish(a, &hello).unwrap();
            req.extend(client.controls.seal(&[2, 60, 2, 30]));
            let mut cfg = [0; 4];
            let s = x4_start(p, req.as_ptr(), cfg.as_mut_ptr());
            if pin != b"000123" {
                assert!(s.is_null());
                continue;
            }
            assert!(!s.is_null());
            assert_eq!(cfg, [2, 60, 2, 30]);
            let mut cmd = [0; 16];
            let msg = client.controls.seal(&[9; 16]);
            assert_eq!(x4_control(s, msg.as_ptr(), cmd.as_mut_ptr()), 1);
            assert_eq!(cmd, [9; 16]);
            assert_eq!(x4_control(s, msg.as_ptr(), cmd.as_mut_ptr()), 0);
            let mut out = [0; 23];
            x4_frame(s, b"xyz".as_ptr(), 3, out.as_mut_ptr());
            assert_eq!(client.video.open(&out[4..]).unwrap(), b"xyz");
            x4_free(s)
        }
    }
}
