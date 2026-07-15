use std::env;
use std::process::ExitCode;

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

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            eprintln!("usage: baseline noop | compute <iterations> | memory <elements> <passes>");
            ExitCode::from(2)
        }
    }
}

fn run() -> Result<(), String> {
    let mut args = env::args().skip(1);
    match args.next().as_deref() {
        Some("noop") => println!("checksum=0"),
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
        _ => return Err("unknown mode".to_owned()),
    }
    if args.next().is_some() {
        return Err("too many arguments".to_owned());
    }
    Ok(())
}
