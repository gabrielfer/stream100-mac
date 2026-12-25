#ifndef CSTREAM100_H
#define CSTREAM100_H
#include <stdbool.h>
#include <stdint.h>

// Transporte USB do Hercules Stream 100 (06f8:e053): controles pela interface 0
// (interrupt IN 0x81) e tela pela interface 1 alt 1 (isochronous OUT 0x01).
typedef struct s100 s100_t;
typedef void (*s100_input_cb)(void *ctx, const uint8_t *report, uint32_t length);
// S100_REPAINT: o envio falhou por tempo suficiente para o painel apagar; redesenhe tudo.
// S100_SLOT: resposta a s100_want; é a hora de montar e enviar o próximo quadro.
enum { S100_DISCONNECTED = 0, S100_CONNECTED = 1, S100_REPAINT = 2, S100_SLOT = 3 };
typedef void (*s100_state_cb)(void *ctx, int state);

typedef struct { uint64_t sent, completed, failed, gaps, late; int32_t last_error; } s100_stats_t;

// Inicia uma thread própria. Os callbacks chegam nessa thread.
s100_t *s100_start(s100_input_cb input, s100_state_cb state, void *ctx);
// Enfileira uma mensagem de comandos para a tela (o terminador 0x00 é incluído aqui).
// `since` (CLOCK_UPTIME_RAW, ns) é o instante do evento que gerou o quadro, para medir o atraso; 0 = não medir.
bool s100_send(s100_t *d, const uint8_t *ops, uint32_t length, uint64_t since);
// Pede um aviso S100_SLOT logo antes do próximo quadro, com a fila vazia. Assim o quadro leva o estado mais recente.
void s100_want(s100_t *d);
uint32_t s100_pending(s100_t *d);
void s100_clear(s100_t *d);
void s100_set_slot_ms(s100_t *d, uint32_t ms);
s100_stats_t s100_stats(s100_t *d);
void s100_stop(s100_t *d);
// Atraso entre o evento e a saída no cabo, em ms, desde a última chamada (que zera a contagem).
typedef struct { uint32_t count; double average, worst; } s100_latency_t;
s100_latency_t s100_take_latency(s100_t *d);
uint16_t s100_crc(const uint8_t *message, uint32_t length);
#endif
