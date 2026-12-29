//! Native OS Credential Store FFI Bridges (macOS `Security.framework` & Windows `Advapi32`).

#[cfg(target_os = "macos")]
pub(super) mod macos_keychain {
    //! Direct native `Security.framework` C FFI (`SecItemCopyMatching` / `SecItemAdd` / `SecItemUpdate` / `SecItemDelete`).
    //! Never spawns `/usr/bin/security`, completely eliminating `ps` / `KERN_PROCARGS2` `argv` secret leaks!
    use super::super::secret_store::repair_legacy_security_hex_secret;
    use core::ffi::c_void;
    use std::ptr;

    const SERVICE: &str = "com.fastshell.workbench.desktop";
    const UTF8_ENCODING: u32 = 0x0800_0100; // kCFStringEncodingUTF8
    const ERR_SEC_SUCCESS: i32 = 0;
    const ERR_SEC_ITEM_NOT_FOUND: i32 = -25300;
    const ERR_SEC_DUPLICATE_ITEM: i32 = -25299;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        static kCFBooleanTrue: *const c_void;

        fn CFStringCreateWithBytes(
            alloc: *const c_void,
            bytes: *const u8,
            num_bytes: isize,
            encoding: u32,
            is_external_representation: u8,
        ) -> *const c_void;
        fn CFDataCreate(alloc: *const c_void, bytes: *const u8, length: isize) -> *const c_void;
        fn CFDataGetLength(the_data: *const c_void) -> isize;
        fn CFDataGetBytePtr(the_data: *const c_void) -> *const u8;
        fn CFDictionaryCreate(
            allocator: *const c_void,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> *const c_void;
        fn CFRelease(cf: *const c_void);
    }

    #[link(name = "Security", kind = "framework")]
    extern "C" {
        static kSecClass: *const c_void;
        static kSecClassGenericPassword: *const c_void;
        static kSecAttrService: *const c_void;
        static kSecAttrAccount: *const c_void;
        static kSecValueData: *const c_void;
        static kSecReturnData: *const c_void;
        static kSecMatchLimit: *const c_void;
        static kSecMatchLimitOne: *const c_void;

        fn SecItemAdd(attributes: *const c_void, result: *mut *const c_void) -> i32;
        fn SecItemCopyMatching(query: *const c_void, result: *mut *const c_void) -> i32;
        fn SecItemUpdate(query: *const c_void, attributes_to_update: *const c_void) -> i32;
        fn SecItemDelete(query: *const c_void) -> i32;
    }

    struct CfGuard(*const c_void);
    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    fn cf_string(s: &str) -> Result<CfGuard, String> {
        let p = unsafe {
            CFStringCreateWithBytes(
                ptr::null(),
                s.as_ptr(),
                s.len() as isize,
                UTF8_ENCODING,
                0,
            )
        };
        if p.is_null() {
            Err("CFStringCreateWithBytes failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    fn cf_data(bytes: &[u8]) -> Result<CfGuard, String> {
        let p = unsafe { CFDataCreate(ptr::null(), bytes.as_ptr(), bytes.len() as isize) };
        if p.is_null() {
            Err("CFDataCreate failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    fn cf_dict(keys: &[*const c_void], vals: &[*const c_void]) -> Result<CfGuard, String> {
        debug_assert_eq!(keys.len(), vals.len());
        let p = unsafe {
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                vals.as_ptr(),
                keys.len() as isize,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            )
        };
        if p.is_null() {
            Err("CFDictionaryCreate failed".into())
        } else {
            Ok(CfGuard(p))
        }
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let data = cf_data(secret.as_bytes())?;

        let add_keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData] };
        let add_vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0, data.0] };
        let add_dict = cf_dict(&add_keys, &add_vals)?;

        let status = unsafe { SecItemAdd(add_dict.0, ptr::null_mut()) };
        if status == ERR_SEC_SUCCESS {
            return Ok(());
        }
        if status == ERR_SEC_DUPLICATE_ITEM {
            let q_keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount] };
            let q_vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0] };
            let q_dict = cf_dict(&q_keys, &q_vals)?;
            let u_keys = unsafe { [kSecValueData] };
            let u_vals = [data.0];
            let u_dict = cf_dict(&u_keys, &u_vals)?;
            let upd = unsafe { SecItemUpdate(q_dict.0, u_dict.0) };
            if upd == ERR_SEC_SUCCESS {
                return Ok(());
            }
            return Err(format!("macOS Keychain SecItemUpdate failed ({upd})"));
        }
        Err(format!("macOS Keychain SecItemAdd failed ({status})"))
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let keys = unsafe {
            [
                kSecClass,
                kSecAttrService,
                kSecAttrAccount,
                kSecReturnData,
                kSecMatchLimit,
            ]
        };
        let vals = unsafe {
            [
                kSecClassGenericPassword,
                svc.0,
                acc.0,
                kCFBooleanTrue,
                kSecMatchLimitOne,
            ]
        };
        let query = cf_dict(&keys, &vals)?;
        let mut out_ref: *const c_void = ptr::null();
        let status = unsafe { SecItemCopyMatching(query.0, &mut out_ref) };
        if status == ERR_SEC_ITEM_NOT_FOUND {
            return Ok(None);
        }
        if status != ERR_SEC_SUCCESS || out_ref.is_null() {
            return Err(format!("macOS Keychain SecItemCopyMatching failed ({status})"));
        }
        let _guard = CfGuard(out_ref);
        let bytes = unsafe {
            let len = CFDataGetLength(out_ref);
            let ptr_bytes = CFDataGetBytePtr(out_ref);
            if len <= 0 || ptr_bytes.is_null() {
                &[][..]
            } else {
                std::slice::from_raw_parts(ptr_bytes, len as usize)
            }
        };
        Ok(Some(String::from_utf8_lossy(bytes).into_owned()))
    }

    pub fn read_legacy_with_hex_repair(account: &str) -> Result<Option<String>, String> {
        Ok(read(account)?.map(|s| repair_legacy_security_hex_secret(&s)))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let svc = cf_string(SERVICE)?;
        let acc = cf_string(account)?;
        let keys = unsafe { [kSecClass, kSecAttrService, kSecAttrAccount] };
        let vals = unsafe { [kSecClassGenericPassword, svc.0, acc.0] };
        let query = cf_dict(&keys, &vals)?;
        let status = unsafe { SecItemDelete(query.0) };
        if status == ERR_SEC_SUCCESS || status == ERR_SEC_ITEM_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("macOS Keychain SecItemDelete failed ({status})"))
        }
    }
}

#[cfg(windows)]
pub(super) mod win32_cred {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    const CRED_TYPE_GENERIC: u32 = 1;
    const CRED_PERSIST_LOCAL_MACHINE: u32 = 2;
    const ERROR_NOT_FOUND: u32 = 1168;

    #[repr(C)]
    struct FILETIME {
        dw_low_date_time: u32,
        dw_high_date_time: u32,
    }

    #[repr(C)]
    struct CREDENTIALW {
        flags: u32,
        cred_type: u32,
        target_name: *mut u16,
        comment: *mut u16,
        last_written: FILETIME,
        credential_blob_size: u32,
        credential_blob: *mut u8,
        persist: u32,
        attribute_count: u32,
        attributes: *mut core::ffi::c_void,
        target_alias: *mut u16,
        user_name: *mut u16,
    }

    #[link(name = "Advapi32")]
    extern "system" {
        fn CredWriteW(credential: *const CREDENTIALW, flags: u32) -> i32;
        fn CredReadW(
            target_name: *const u16,
            cred_type: u32,
            flags: u32,
            credential: *mut *mut CREDENTIALW,
        ) -> i32;
        fn CredDeleteW(target_name: *const u16, cred_type: u32, flags: u32) -> i32;
        fn CredFree(buffer: *mut core::ffi::c_void);
    }

    #[link(name = "Kernel32")]
    extern "system" {
        fn GetLastError() -> u32;
    }

    fn target_wide(account: &str) -> Vec<u16> {
        let name = format!("FastShell/{account}");
        OsStr::new(&name)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    }

    pub fn write(account: &str, secret: &str) -> Result<(), String> {
        let mut target = target_wide(account);
        let mut user: Vec<u16> = OsStr::new(account)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect();
        let mut blob = secret.as_bytes().to_vec();
        let cred = CREDENTIALW {
            flags: 0,
            cred_type: CRED_TYPE_GENERIC,
            target_name: target.as_mut_ptr(),
            comment: ptr::null_mut(),
            last_written: FILETIME {
                dw_low_date_time: 0,
                dw_high_date_time: 0,
            },
            credential_blob_size: blob.len() as u32,
            credential_blob: blob.as_mut_ptr(),
            persist: CRED_PERSIST_LOCAL_MACHINE,
            attribute_count: 0,
            attributes: ptr::null_mut(),
            target_alias: ptr::null_mut(),
            user_name: user.as_mut_ptr(),
        };
        // SAFETY: All pointers in `cred` reference live stack buffers valid for the duration of `CredWriteW`.
        let ok = unsafe { CredWriteW(&cred, 0) };
        if ok != 0 {
            Ok(())
        } else {
            let code = unsafe { GetLastError() };
            Err(format!("Windows Credential Manager write failed ({code})"))
        }
    }

    pub fn read(account: &str) -> Result<Option<String>, String> {
        let target = target_wide(account);
        let mut pcred: *mut CREDENTIALW = ptr::null_mut();
        // SAFETY: `target` is NUL-terminated UTF-16 and `pcred` receives an OS-allocated CREDENTIALW freed via `CredFree`.
        let ok = unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut pcred) };
        if ok == 0 {
            let code = unsafe { GetLastError() };
            if code == ERROR_NOT_FOUND {
                return Ok(None);
            }
            return Err(format!("Windows Credential Manager read failed ({code})"));
        }
        let result = unsafe {
            let cred = &*pcred;
            let bytes = if cred.credential_blob.is_null() || cred.credential_blob_size == 0 {
                &[][..]
            } else {
                std::slice::from_raw_parts(cred.credential_blob, cred.credential_blob_size as usize)
            };
            let text = String::from_utf8_lossy(bytes).into_owned();
            CredFree(pcred.cast());
            text
        };
        Ok(Some(result))
    }

    pub fn delete(account: &str) -> Result<(), String> {
        let target = target_wide(account);
        // SAFETY: `target` is NUL-terminated UTF-16.
        let ok = unsafe { CredDeleteW(target.as_ptr(), CRED_TYPE_GENERIC, 0) };
        if ok != 0 {
            return Ok(());
        }
        let code = unsafe { GetLastError() };
        if code == ERROR_NOT_FOUND {
            Ok(())
        } else {
            Err(format!("Windows Credential Manager delete failed ({code})"))
        }
    }
}
