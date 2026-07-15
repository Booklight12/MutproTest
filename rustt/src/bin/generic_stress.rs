const MUL: u64 = 0x9e37_79b1_85eb_ca87;
const ADD: u64 = 0xc2b2_ae3d_27d4_eb4f;

#[inline(always)]
fn step(mut state: u64, input: u64) -> u64 {
    state = state.wrapping_mul(MUL).wrapping_add(input);
    state ^= state.rotate_left(13);
    state.wrapping_add(ADD)
}

#[inline(never)]
fn kernel<const N: usize>(mut state: u64) -> u64 {
    for i in 0..N {
        state = step(state, ((N as u64) << 32) ^ i as u64);
    }
    state
}

macro_rules! instantiate {
    ($state:ident; $($n:literal),+ $(,)?) => {
        $(
            $state = kernel::<$n>($state);
        )+
    };
}

fn main() {
    let mut state = 0x1234_5678_9abc_def0_u64;
    instantiate!(state;
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
        17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32,
        33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48,
        49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64,
        65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80,
        81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96,
        97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112,
        113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128,
    );
    println!("checksum={state}");
}
