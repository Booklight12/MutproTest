use std::alloc::{Layout, alloc, dealloc, handle_alloc_error};
use std::collections::HashMap;
use std::env;
use std::hint::black_box;
use std::process::ExitCode;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

const MUL: u64 = 0x9e37_79b1_85eb_ca87;
const ADD: u64 = 0xc2b2_ae3d_27d4_eb4f;

#[inline(always)]
fn step(mut state: u64, input: u64) -> u64 {
    state = state.wrapping_mul(MUL).wrapping_add(input);
    state ^= state.rotate_left(13);
    state.wrapping_add(ADD)
}

fn parse_u64(value: Option<String>, name: &str) -> Result<u64, String> {
    value
        .ok_or_else(|| format!("missing {name}"))?
        .parse::<u64>()
        .map_err(|_| format!("invalid {name}"))
}

fn parse_usize(value: Option<String>, name: &str) -> Result<usize, String> {
    usize::try_from(parse_u64(value, name)?).map_err(|_| format!("{name} too large"))
}

fn thread_kernel(thread_id: u64, iterations: u64, salt: u64) -> u64 {
    let mut state = 0x1234_5678_9abc_def0_u64 ^ thread_id ^ salt.rotate_left(17);
    for i in 0..iterations {
        state = step(state, (thread_id << 48) ^ salt ^ i);
    }
    state
}

fn run_parallel(threads: usize, iterations: u64) -> u64 {
    let mut handles = Vec::with_capacity(threads);
    for thread_id in 0..threads {
        handles.push(thread::spawn(move || {
            thread_kernel(thread_id as u64, iterations, 0)
        }));
    }
    handles
        .into_iter()
        .enumerate()
        .fold(0_u64, |hash, (i, handle)| {
            step(hash ^ handle.join().expect("worker panicked"), i as u64)
        })
}

fn run_spawn(rounds: u64, threads: usize) -> u64 {
    let mut checksum = 0_u64;
    for round in 0..rounds {
        let mut handles = Vec::with_capacity(threads);
        for thread_id in 0..threads {
            handles.push(thread::spawn(move || {
                thread_kernel(thread_id as u64, 1000, round)
            }));
        }
        for (thread_id, handle) in handles.into_iter().enumerate() {
            checksum = step(
                checksum ^ handle.join().expect("worker panicked"),
                (round << 32) ^ thread_id as u64,
            );
        }
    }
    checksum
}

fn run_atomic(threads: usize, increments: u64) -> u64 {
    let counter = Arc::new(AtomicU64::new(0));
    let mut handles = Vec::with_capacity(threads);
    for _ in 0..threads {
        let counter = Arc::clone(&counter);
        handles.push(thread::spawn(move || {
            for _ in 0..increments {
                counter.fetch_add(1, Ordering::Relaxed);
            }
        }));
    }
    for handle in handles {
        handle.join().expect("worker panicked");
    }
    counter.load(Ordering::Relaxed)
}

fn run_mutex(threads: usize, increments: u64) -> u64 {
    let counter = Arc::new(Mutex::new(0_u64));
    let mut handles = Vec::with_capacity(threads);
    for _ in 0..threads {
        let counter = Arc::clone(&counter);
        handles.push(thread::spawn(move || {
            for _ in 0..increments {
                *counter.lock().expect("mutex poisoned") += 1;
            }
        }));
    }
    for handle in handles {
        handle.join().expect("worker panicked");
    }
    let result = *counter.lock().expect("mutex poisoned");
    result
}

fn run_alloc_fixed(count: usize, size: usize) -> u64 {
    let layout = Layout::from_size_align(size.max(1), 1).expect("valid layout");
    let mut blocks = Vec::with_capacity(count);
    for i in 0..count {
        let pointer = unsafe { alloc(layout) };
        if pointer.is_null() {
            handle_alloc_error(layout);
        }
        unsafe {
            pointer.write((i as u8).wrapping_mul(17));
            pointer
                .add(layout.size() - 1)
                .write((i as u8).wrapping_mul(31));
        }
        blocks.push(pointer);
    }
    let mut checksum = 0_u64;
    for (i, pointer) in blocks.iter().copied().enumerate() {
        let value = unsafe {
            u64::from(pointer.read()) | (u64::from(pointer.add(layout.size() - 1).read()) << 8)
        };
        checksum = step(checksum ^ value, i as u64);
    }
    for pointer in blocks.into_iter().rev() {
        unsafe { dealloc(pointer, layout) };
    }
    checksum
}

fn mixed_size(i: usize) -> usize {
    const SIZES: [usize; 8] = [16, 24, 32, 64, 128, 256, 1024, 4096];
    SIZES[i & 7]
}

fn run_alloc_mixed(count: usize) -> u64 {
    let mut blocks = Vec::with_capacity(count);
    for i in 0..count {
        let layout = Layout::from_size_align(mixed_size(i), 1).expect("valid layout");
        let pointer = unsafe { alloc(layout) };
        if pointer.is_null() {
            handle_alloc_error(layout);
        }
        unsafe {
            pointer.write((i as u8).wrapping_mul(17));
            pointer
                .add(layout.size() - 1)
                .write((i as u8).wrapping_mul(31));
        }
        blocks.push((pointer, layout));
    }
    let mut checksum = 0_u64;
    for (i, (pointer, layout)) in blocks.iter().copied().enumerate() {
        let value = unsafe {
            u64::from(pointer.read()) | (u64::from(pointer.add(layout.size() - 1).read()) << 8)
        };
        checksum = step(checksum ^ value, i as u64);
    }
    for (pointer, layout) in blocks.into_iter().rev() {
        unsafe { dealloc(pointer, layout) };
    }
    checksum
}

fn run_alloc_churn(count: u64, size: usize) -> u64 {
    let layout = Layout::from_size_align(size.max(1), 1).expect("valid layout");
    let mut checksum = 0_u64;
    for i in 0..count {
        let pointer = unsafe { alloc(layout) };
        if pointer.is_null() {
            handle_alloc_error(layout);
        }
        let value = (i as u8).wrapping_mul(17);
        unsafe { pointer.write(value) };
        checksum = step(
            checksum ^ u64::from(unsafe { black_box(pointer).read() }),
            i,
        );
        unsafe { dealloc(pointer, layout) };
    }
    checksum
}

struct Node {
    value: u64,
    next: *mut Node,
}

fn run_small_objects(count: usize) -> u64 {
    let mut nodes = Vec::with_capacity(count);
    let mut head = ptr::null_mut();
    let mut seed = 0x1234_5678_9abc_def0_u64;
    for i in 0..count {
        seed = step(seed, i as u64);
        let node = Box::into_raw(Box::new(Node {
            value: seed,
            next: head,
        }));
        nodes.push(node);
        head = node;
    }
    let mut checksum = 0_u64;
    let mut index = 0_u64;
    while !head.is_null() {
        unsafe {
            checksum = step(checksum ^ (*head).value, index);
            head = (*head).next;
        }
        index += 1;
    }
    for node in nodes {
        unsafe { drop(Box::from_raw(node)) };
    }
    checksum
}

#[derive(Clone, Copy)]
struct Small {
    a: u64,
    b: u64,
}

fn run_vec_objects(count: usize, passes: u64) -> u64 {
    let mut values = Vec::with_capacity(count);
    let mut seed = 0x1234_5678_9abc_def0_u64;
    for i in 0..count {
        seed = step(seed, i as u64);
        values.push(Small {
            a: seed,
            b: seed ^ i as u64,
        });
    }
    for pass in 0..passes {
        for (i, value) in values.iter_mut().enumerate() {
            value.a = step(value.a, value.b ^ pass);
            value.b = step(value.b, value.a ^ i as u64);
        }
    }
    values.iter().enumerate().fold(0_u64, |hash, (i, value)| {
        step(hash ^ value.a ^ value.b, i as u64)
    })
}

fn run_hashmap(count: usize) -> u64 {
    let mut map = HashMap::with_capacity(count);
    let mut seed = 0x1234_5678_9abc_def0_u64;
    for i in 0..count {
        seed = step(seed, i as u64);
        map.insert(seed, i as u64);
    }
    seed = 0x1234_5678_9abc_def0_u64;
    let mut checksum = 0_u64;
    for i in 0..count {
        seed = step(seed, i as u64);
        checksum = step(checksum ^ map[&seed], seed);
    }
    checksum
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            eprintln!("usage: bench <mode> [parameters]");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<(), String> {
    let mut args = env::args().skip(1);
    match args.next().as_deref() {
        Some("noop") => {
            println!("checksum=0");
        }
        Some("compute") => {
            let iterations = parse_u64(args.next(), "iterations")?;
            let mut state = 0x1234_5678_9abc_def0_u64;
            for i in 0..iterations {
                state = step(state, i);
            }
            println!("checksum={state}");
        }
        Some("memory") => {
            let elements_u64 = parse_u64(args.next(), "elements")?;
            let passes = parse_u64(args.next(), "passes")?;
            let elements = usize::try_from(elements_u64).map_err(|_| "elements too large")?;
            let mut values = vec![0_u64; elements];
            let mut seed = 0x1234_5678_9abc_def0_u64;

            for (i, value) in values.iter_mut().enumerate() {
                seed = step(seed, i as u64);
                *value = seed;
            }
            for pass in 0..passes {
                for (i, value) in values.iter_mut().enumerate() {
                    *value = step(*value, (pass << 32) ^ i as u64);
                }
            }

            let checksum = values
                .iter()
                .enumerate()
                .fold(0_u64, |hash, (i, value)| step(hash ^ *value, i as u64));
            println!("checksum={checksum}");
        }
        Some("parallel") => {
            let threads = parse_usize(args.next(), "threads")?;
            let iterations = parse_u64(args.next(), "iterations-per-thread")?;
            println!("checksum={}", run_parallel(threads, iterations));
        }
        Some("spawn") => {
            let rounds = parse_u64(args.next(), "rounds")?;
            let threads = parse_usize(args.next(), "threads")?;
            println!("checksum={}", run_spawn(rounds, threads));
        }
        Some("atomic") => {
            let threads = parse_usize(args.next(), "threads")?;
            let increments = parse_u64(args.next(), "increments-per-thread")?;
            println!("checksum={}", run_atomic(threads, increments));
        }
        Some("mutex") => {
            let threads = parse_usize(args.next(), "threads")?;
            let increments = parse_u64(args.next(), "increments-per-thread")?;
            println!("checksum={}", run_mutex(threads, increments));
        }
        Some("alloc-fixed") => {
            let count = parse_usize(args.next(), "count")?;
            let size = parse_usize(args.next(), "size")?;
            println!("checksum={}", run_alloc_fixed(count, size));
        }
        Some("alloc-mixed") => {
            let count = parse_usize(args.next(), "count")?;
            println!("checksum={}", run_alloc_mixed(count));
        }
        Some("alloc-churn") => {
            let count = parse_u64(args.next(), "count")?;
            let size = parse_usize(args.next(), "size")?;
            println!("checksum={}", run_alloc_churn(count, size));
        }
        Some("small-objects") => {
            let count = parse_usize(args.next(), "count")?;
            println!("checksum={}", run_small_objects(count));
        }
        Some("vec-objects") => {
            let count = parse_usize(args.next(), "count")?;
            let passes = parse_u64(args.next(), "passes")?;
            println!("checksum={}", run_vec_objects(count, passes));
        }
        Some("hashmap") => {
            let count = parse_usize(args.next(), "count")?;
            println!("checksum={}", run_hashmap(count));
        }
        _ => return Err("unknown mode".to_owned()),
    }
    if args.next().is_some() {
        return Err("too many arguments".to_owned());
    }
    Ok(())
}
