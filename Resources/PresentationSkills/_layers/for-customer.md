---
says: A version for the customer: the answer in the customer's terms, with no internal names.
label: For the customer
walks: false
parts: customer=Prose
voice: One sentence: what the customer gets, and what it costs them. Never speak about what is or is not written.
---
A shared layer. A pack takes it by listing `for-customer` in its contract's layers. Write it only when Bicycle asks for this section.
Write for a customer who does not know the project: no file names, no code, no internal names, no model or provider names.
Start with the answer in one sentence: what was picked or recommended, and what it means for the customer.
Then two to four short points: what the customer gets, what it costs them or what they give up, and when it would change.
Use the same case and the same numbers as the rest of the answer. Do not add a claim the answer does not make.
Write all text in ASD-STE100: one idea in each sentence, 20 words or fewer, active voice, simple tenses.
When the plan is JSON, write the layer as `customer_version`: `{"summary": <the answer sentence>, "points": [<the points>]}`.
