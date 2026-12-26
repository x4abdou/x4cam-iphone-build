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
// C ABI for iOS. All calls on a given stream are serialized on the sender queue.
// Inputs are 20 ASCII hex characters, 32 bytes of challenges, 20 bytes of ciphertext.
#[no_mangle]
pub unsafe extern "C" fn x4_start(
    code: *const u8,
    salt: *const u8,
    request: *const u8,
    settings: *mut u8,
) -> *mut Link {
    let Ok(c) = std::str::from_utf8(slice::from_raw_parts(code, 20)) else {
        return std::ptr::null_mut();
    };
    let mut l = Link::new(c, slice::from_raw_parts(salt, 32));
    let Some(s) = l.open(slice::from_raw_parts(request, 20)) else {
        return std::ptr::null_mut();
    };
    settings.copy_from_nonoverlapping(s.as_ptr(), 4);
    Box::into_raw(Box::new(l))
}
// Output must have room for len + 20 bytes.
#[no_mangle]
pub unsafe extern "C" fn x4_frame(link: *mut Link, src: *const u8, len: usize, out: *mut u8) {
    let v = (*link).seal(slice::from_raw_parts(src, len));
    out.copy_from_nonoverlapping((v.len() as u32).to_be_bytes().as_ptr(), 4);
    out.add(4).copy_from_nonoverlapping(v.as_ptr(), v.len())
}
#[no_mangle]
pub unsafe extern "C" fn x4_free(link: *mut Link) {
    drop(Box::from_raw(link))
}
#[test]
fn round_trip() {
    unsafe {
        let c = "0123456789abcdef0123";
        let salt = [7; 32];
        let mut client = Link::new(c, &salt);
        let req = client.seal(&[1, 60, 0, 22]);
        let mut cfg = [0; 4];
        let p = x4_start(c.as_ptr(), salt.as_ptr(), req.as_ptr(), cfg.as_mut_ptr());
        assert!(!p.is_null());
        assert_eq!(cfg, [1, 60, 0, 22]);
        let mut out = [0; 23];
        x4_frame(p, b"xyz".as_ptr(), 3, out.as_mut_ptr());
        assert_eq!(client.open(&out[4..]).unwrap(), b"xyz");
        assert!(client.open(&out[4..]).is_none());
        x4_free(p);
    }
}
