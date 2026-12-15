{
  Comment: 'stefunny e2e test',
  StartAt: 'Hello',
  States: {
    Hello: {
      Type: 'Pass',
      Result: {
        greeting: '{{ env `E2E_GREETING` `hello` }}',
      },
      ResultPath: '$.result',
      Next: 'World',
    },
    World: {
      Type: 'Pass',
      End: true,
    },
  },
}
