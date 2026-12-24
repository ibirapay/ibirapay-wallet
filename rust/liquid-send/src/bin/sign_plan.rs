// Oracle driver: plan JSON on stdin, signed tx hex (or ERROR:...) on stdout.
// Used by the P6 lab tests (testmempoolaccept + mine + receiving wallet), not by the app.
use std::io::Read;

fn main() {
    let mut buf = String::new();
    if std::io::stdin().read_to_string(&mut buf).is_err() {
        println!("ERROR:PLAN_JSON: stdin read failed");
        std::process::exit(1);
    }
    match liquid_send::build::build_and_sign(&mut rand::rngs::OsRng, &buf) {
        Ok(hex) => {
            println!("{hex}");
        }
        Err(e) => {
            println!("ERROR:{e}");
            std::process::exit(1);
        }
    }
}
