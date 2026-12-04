# More question types (docs/SPEC.md §4.10): match pairs things up, order puts
# steps in sequence, fill chooses each blank's word. In a live session the
# learner can also type why they answered as they did; the tutor reads it.
title "Derivatives: the power rule"
r: tex 0,2.2 "\frac{d}{dx}\,x^n = n\,x^{n-1}" size=0.9
say "The power rule: bring the power down in front, then lower the power by one."
ex: tex 0,0.4 "\frac{d}{dx}\,x^3 = 3x^2" size=0.7 color=yellow
say "So x cubed becomes three x squared."

q_mq_1: order "Put the steps for differentiating 5x⁴ in order." "Bring the power 4 down as a factor" "Multiply it by the 5 in front: 20" "Lower the power by one: x³" "Write the result: 20x³" explain="Bring down the power, multiply by the coefficient, lower the power, and the derivative is twenty x cubed."

fade ex 0
say "Now a few functions and their slopes."
q_mq_2: match "Match each function to its derivative." "x²|2x" "x³|3x²" "5x|5" "7|0" extra="x|3x" explain="Each power comes down and drops by one; a constant has slope zero."

q_mq_3: fill "Complete the rule." "The derivative of xⁿ is [n|n-1|x] times x to the power [n-1|n|n+1]." hide=r explain="n times x to the n minus one."
say "That is the power rule. Press Practice to try these again."
