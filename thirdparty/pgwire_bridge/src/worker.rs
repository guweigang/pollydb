// SQL runs on threads created by V so its allocator and GC own their stacks.
use std::ffi::c_void;
use std::sync::Mutex;
use tokio::sync::{mpsc, oneshot};

use crate::{Dispatch, receive};

pub(crate) struct Work {
    pub(crate) before: Vec<Vec<u8>>,
    pub(crate) request: Vec<u8>,
    pub(crate) reply: oneshot::Sender<Vec<u8>>,
}

pub struct Workers {
    sender: Mutex<Option<mpsc::Sender<Work>>>,
    receiver: Mutex<mpsc::Receiver<Work>>,
}

impl Workers {
    pub(crate) fn sender(&self) -> mpsc::Sender<Work> {
        self.sender
            .lock()
            .unwrap()
            .as_ref()
            .expect("worker pool is running")
            .clone()
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn polly_pgwire_workers_create() -> *mut Workers {
    let (sender, receiver) = mpsc::channel(256);
    Box::into_raw(Box::new(Workers {
        sender: Mutex::new(Some(sender)),
        receiver: Mutex::new(receiver),
    }))
}

/// # Safety
/// The pool and callback context must remain live until the worker exits.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_pgwire_worker(
    pool: *const Workers,
    context: *mut c_void,
    dispatch: Dispatch,
) {
    let pool = unsafe { &*pool };
    loop {
        let work = pool.receiver.lock().unwrap().blocking_recv();
        let Some(work) = work else { return };
        let mut output = Vec::<u8>::new();
        let mut call = |request: &[u8]| {
            output.clear();
            dispatch(
                context,
                request.as_ptr(),
                request.len() as u64,
                (&mut output as *mut Vec<u8>).cast(),
                receive,
            );
        };
        for request in &work.before {
            call(request);
        }
        call(&work.request);
        let _ = work.reply.send(output);
    }
}

/// # Safety
/// The listener has stopped and all workers must be joined before freeing the pool.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_pgwire_workers_stop(pool: *const Workers) {
    unsafe { &*pool }.sender.lock().unwrap().take();
}

/// # Safety
/// All workers and the listener must have exited.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_pgwire_workers_free(pool: *mut Workers) {
    drop(unsafe { Box::from_raw(pool) });
}
