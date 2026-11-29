/* The board console and exit over USART1 on an STM32F1 (PA9 TX, 115200 8N1
   at 8 MHz HSI on silicon): what a real Blue Pill prints through a USB-serial
   adapter, and what Renode's STM32F103 model captures. The two board hooks
   the Tuck runtime calls, as boards/common/semihosting.c defines them for QEMU:

     void tuck_board_puts(const char *s)   write a NUL-terminated string
     void tuck_board_exit(int rc)          end the run with status rc

   There is no host to hand a status to, so the exit prints `TUCK_EXIT <rc>`
   as its last line and stops the core; tools/metal/renode-run.sh reads that
   line, and a person at a serial terminal sees the same thing. */
#define RCC_APB2ENR (*(volatile unsigned int *)0x40021018u)
#define USART1_SR   (*(volatile unsigned int *)0x40013800u)
#define USART1_DR   (*(volatile unsigned int *)0x40013804u)
#define USART1_BRR  (*(volatile unsigned int *)0x40013808u)
#define USART1_CR1  (*(volatile unsigned int *)0x4001380Cu)

static int uart_ready;

static void uart_init(void) {
  RCC_APB2ENR |= (1u << 14) | (1u << 2);   /* USART1, GPIOA */
  USART1_BRR = 0x45;                       /* 8 MHz / 115200 */
  USART1_CR1 = (1u << 13) | (1u << 3);     /* UE, TE */
  uart_ready = 1;
}

static void uart_putc(char c) {
  while (!(USART1_SR & (1u << 7))) {}      /* TXE */
  USART1_DR = (unsigned char)c;
}

void tuck_board_puts(const char *s) {
  if (!uart_ready) uart_init();
  for (; *s; s++) uart_putc(*s);
}

void tuck_board_exit(int rc) {
  char buf[24];
  char digits[12];
  int n = 0, i = 0;
  unsigned int u = rc < 0 ? 0u - (unsigned int)rc : (unsigned int)rc;
  const char *p = "TUCK_EXIT ";
  while (*p) buf[i++] = *p++;
  if (rc < 0) buf[i++] = '-';
  do { digits[n++] = (char)('0' + u % 10); u /= 10; } while (u);
  while (n) buf[i++] = digits[--n];
  buf[i++] = '\n';
  buf[i] = 0;
  tuck_board_puts(buf);
  while (!(USART1_SR & (1u << 6))) {}      /* TC: the last byte is out */
  for (;;) __asm volatile("cpsid i\n\twfi");
}
