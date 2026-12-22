__attribute__((import_module("extism:host/env"), import_name("input_length")))
extern unsigned long long imported_input_length(void);
unsigned long long input_length(void) { return imported_input_length(); }
